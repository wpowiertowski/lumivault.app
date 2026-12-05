import Foundation
import CryptoKit

actor ReconciliationService {
    private let b2Service: B2Service
    private let hasher = HasherService()

    init(b2Service: B2Service = B2Service()) {
        self.b2Service = b2Service
    }

    // The local library is included as a `VolumeSnapshot` by the production call sites (the
    // Integrity views) via `StorageResolver.librarySnapshot()`, so this service stays a pure
    // function of its inputs and unit tests never touch the real `~/Pictures/LumiVault`.

    // MARK: - Full Reconciliation

    func reconcile(
        snapshots: [ImageSnapshot],
        volumes: [VolumeSnapshot],
        b2Credentials: B2Credentials?,
        verifyHashes: Bool = false,
        scanOrphans: Bool = true,
        knownB2FileIds: Set<String> = [],
        keyring: EncryptionKeyring = .empty,
        verifyEncryptedB2: Bool = false,
        progress: ReconciliationProgress
    ) async -> ReconciliationReport {
        var discrepancies: [Discrepancy] = []
        var scannedB2Files = 0
        var unverifiedEncrypted = Set<String>()

        // Phase 1: Scan volumes (existence check)
        await MainActor.run { progress.phase = .scanningVolumes }
        let volumeResults = await scanVolumes(snapshots: snapshots, volumes: volumes, scanOrphans: scanOrphans, progress: progress)
        discrepancies.append(contentsOf: volumeResults)

        // Phase 2: Verify file hashes on volumes (optional, slow)
        if verifyHashes {
            await MainActor.run { progress.phase = .verifyingHashes }
            let (hashResults, unverified) = await verifyFileHashes(
                snapshots: snapshots, volumes: volumes, keyring: keyring, progress: progress
            )
            discrepancies.append(contentsOf: hashResults)
            unverifiedEncrypted.formUnion(unverified)
        }

        // Phase 3: Scan B2
        if let credentials = b2Credentials {
            await MainActor.run { progress.phase = .scanningB2 }
            do {
                let b2Files = try await b2Service.listAllFiles(
                    bucketId: credentials.bucketId,
                    credentials: credentials
                )
                scannedB2Files = b2Files.count
                let b2Results = await Self.confirmingGone(
                    Self.diffB2(snapshots: snapshots, b2Files: b2Files, knownB2FileIds: knownB2FileIds),
                    snapshots: snapshots, b2Files: b2Files
                ) { [b2Service] fileId in
                    try? await b2Service.fileIdExists(fileId: fileId, credentials: credentials)
                }
                discrepancies.append(contentsOf: b2Results)
                await MainActor.run { progress.discrepanciesFound = discrepancies.count }

                // Phase 4: Decrypt-check encrypted B2 copies (optional: downloads each).
                // Every encrypted photo whose recorded id the scan didn't already find
                // missing or out of date — an older version at its path included: the
                // name listing shows only the newest, and the old merge could leave a
                // record on either import's upload.
                if verifyEncryptedB2 {
                    let alreadyFound = Set(b2Results.compactMap { finding -> String? in
                        switch finding.kind {
                        case .danglingB2FileId, .staleB2FileId: finding.sha256
                        default: nil
                        }
                    })
                    let (b2Bad, unverified) = await verifyEncryptedB2Copies(
                        snapshots.filter { $0.b2FileId != nil && !alreadyFound.contains($0.sha256) },
                        keyring: keyring, credentials: credentials, progress: progress
                    )
                    discrepancies.append(contentsOf: b2Bad)
                    unverifiedEncrypted.formUnion(unverified)
                }
            } catch {
                // B2 scan failure is non-fatal — report volume results only
            }
        }

        await MainActor.run {
            progress.discrepanciesFound = discrepancies.count
            progress.phase = .complete
        }

        return ReconciliationReport(
            discrepancies: discrepancies,
            scannedImages: snapshots.count,
            scannedVolumes: volumes.count,
            scannedB2Files: scannedB2Files,
            unverifiedEncrypted: unverifiedEncrypted.count
        )
    }

    /// Download each encrypted photo's B2 copy and check it decrypts with the
    /// photo's key and nonce. The old field-by-field merge could leave an entry
    /// with one import's B2 id and another's nonce: the id exists, so the scan
    /// passed it, yet the photo never decrypted. Photos whose key isn't unlocked
    /// are returned as unverified, not reported.
    private func verifyEncryptedB2Copies(
        _ snapshots: [ImageSnapshot],
        keyring: EncryptionKeyring,
        credentials: B2Credentials,
        progress: ReconciliationProgress
    ) async -> ([Discrepancy], Set<String>) {
        let encrypted = snapshots.filter(\.isEncrypted)
        await MainActor.run {
            progress.phase = .verifyingB2
            progress.totalItems = encrypted.count
            progress.processedItems = 0
        }
        var found: [Discrepancy] = []
        var unverified = Set<String>()
        for (index, snapshot) in encrypted.enumerated() {
            if keyring.key(for: snapshot.encryptionKeyId) == nil || snapshot.encryptionNonce == nil {
                unverified.insert(snapshot.sha256)
            } else if let fileId = snapshot.b2FileId,
                      let data = try? await b2Service.downloadFile(fileId: fileId, credentials: credentials) {
                if keyring.verifies(data, for: snapshot) == false {
                    found.append(Discrepancy(sha256: snapshot.sha256, filename: snapshot.filename, kind: .b2Undecryptable))
                    await MainActor.run { progress.discrepanciesFound += 1 }
                }
            } else {
                unverified.insert(snapshot.sha256)   // download failed: not known bad
            }
            let done = index + 1
            await MainActor.run { progress.processedItems = done }
        }
        return (found, unverified)
    }

    // MARK: - Volume Scanning

    private func scanVolumes(
        snapshots: [ImageSnapshot],
        volumes: [VolumeSnapshot],
        scanOrphans: Bool,
        progress: ReconciliationProgress
    ) async -> [Discrepancy] {
        var discrepancies: [Discrepancy] = []
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0) })

        // Build set of known (volumeID, relativePath) for orphan detection
        var knownPaths: [String: Set<String>] = [:] // volumeID -> set of relativePaths
        for snapshot in snapshots {
            for location in snapshot.storageLocations {
                knownPaths[location.volumeID, default: []].insert(location.relativePath)
            }
        }

        await MainActor.run {
            progress.totalItems = snapshots.count
            progress.processedItems = 0
        }

        // Check each image's declared storage locations
        for (index, snapshot) in snapshots.enumerated() {
            for location in snapshot.storageLocations {
                guard let volume = volumeMap[location.volumeID] else { continue }

                let fileURL = volume.mountURL.appendingPathComponent(location.relativePath)
                if !FileManager.default.fileExists(atPath: fileURL.path) {
                    discrepancies.append(Discrepancy(
                        sha256: snapshot.sha256,
                        filename: snapshot.filename,
                        kind: .danglingLocation(volumeID: location.volumeID)
                    ))
                }
            }

            await MainActor.run {
                progress.processedItems = index + 1
                progress.discrepanciesFound = discrepancies.count
            }
        }

        // Detect orphans: files on volumes not tracked in any snapshot
        // Skip when verifying a subset of images (e.g. single image or album)
        if scanOrphans {
            for volume in volumes {
                let orphans = findOrphansOnVolume(mountURL: volume.mountURL, knownPaths: knownPaths[volume.volumeID] ?? [])
                for path in orphans {
                    discrepancies.append(Discrepancy(
                        sha256: "",
                        filename: URL(fileURLWithPath: path).lastPathComponent,
                        kind: .orphanOnVolume(volumeID: volume.volumeID, path: path)
                    ))
                }
            }
        }

        return discrepancies
    }

    private func findOrphansOnVolume(mountURL: URL, knownPaths: Set<String>) -> [String] {
        var orphans: [String] = []
        let fm = FileManager.default

        // Only scan LumiVault's directory structure (year/month/day/album)
        guard let yearDirs = try? fm.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil) else {
            return orphans
        }

        for yearDir in yearDirs {
            guard yearDir.hasDirectoryPath,
                  let monthDirs = try? fm.contentsOfDirectory(at: yearDir, includingPropertiesForKeys: nil) else { continue }

            for monthDir in monthDirs {
                guard monthDir.hasDirectoryPath,
                      let dayDirs = try? fm.contentsOfDirectory(at: monthDir, includingPropertiesForKeys: nil) else { continue }

                for dayDir in dayDirs {
                    guard dayDir.hasDirectoryPath,
                          let albumDirs = try? fm.contentsOfDirectory(at: dayDir, includingPropertiesForKeys: nil) else { continue }

                    for albumDir in albumDirs {
                        guard albumDir.hasDirectoryPath,
                              let files = try? fm.contentsOfDirectory(at: albumDir, includingPropertiesForKeys: nil) else { continue }

                        let year = yearDir.lastPathComponent
                        let month = monthDir.lastPathComponent
                        let day = dayDir.lastPathComponent
                        let album = albumDir.lastPathComponent

                        for file in files where !file.hasDirectoryPath {
                            // Skip PAR2 files — they're companion files, not primary images
                            if file.pathExtension == "par2" { continue }

                            let relativePath = "\(year)/\(month)/\(day)/\(album)/\(file.lastPathComponent)"
                            if !knownPaths.contains(relativePath) {
                                orphans.append(relativePath)
                            }
                        }
                    }
                }
            }
        }

        return orphans
    }

    // MARK: - Hash Verification

    /// An encrypted photo's copies hold ciphertext, which never hashes to its
    /// sha256: they're checked by decrypting with its key instead (every one was
    /// reported corrupted, and auto-repair found no "healthy" copy for any).
    /// Without its key unlocked, a copy is returned as unverified.
    private func verifyFileHashes(
        snapshots: [ImageSnapshot],
        volumes: [VolumeSnapshot],
        keyring: EncryptionKeyring,
        progress: ReconciliationProgress
    ) async -> ([Discrepancy], Set<String>) {
        var discrepancies: [Discrepancy] = []
        var unverified = Set<String>()
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0) })

        // Count total files to verify for progress
        let totalFiles = snapshots.reduce(0) { $0 + $1.storageLocations.count }
        await MainActor.run {
            progress.totalItems = totalFiles
            progress.processedItems = 0
        }

        var verified = 0
        for snapshot in snapshots {
            for location in snapshot.storageLocations {
                guard let volume = volumeMap[location.volumeID] else {
                    verified += 1
                    continue
                }

                let fileURL = volume.mountURL.appendingPathComponent(location.relativePath)
                if snapshot.isEncrypted, FileManager.default.fileExists(atPath: fileURL.path) {
                    // No key or nonce to check with (locked after every launch): not read
                    // at all — a video is gigabytes, read for nothing.
                    if keyring.key(for: snapshot.encryptionKeyId) == nil || snapshot.encryptionNonce == nil {
                        unverified.insert(snapshot.sha256)
                    } else if let data = try? Data(contentsOf: fileURL), let ok = keyring.verifies(data, for: snapshot) {
                        if !ok {
                            discrepancies.append(Discrepancy(
                                sha256: snapshot.sha256,
                                filename: snapshot.filename,
                                kind: .hashMismatch(volumeID: location.volumeID, expected: snapshot.sha256,
                                                    actual: "doesn't decrypt with its key")
                            ))
                        }
                    } else {
                        unverified.insert(snapshot.sha256)
                    }
                } else if FileManager.default.fileExists(atPath: fileURL.path) {
                    if let actualHash = try? await hasher.sha256(of: fileURL),
                       actualHash != snapshot.sha256 {
                        discrepancies.append(Discrepancy(
                            sha256: snapshot.sha256,
                            filename: snapshot.filename,
                            kind: .hashMismatch(
                                volumeID: location.volumeID,
                                expected: snapshot.sha256,
                                actual: actualHash
                            )
                        ))
                    }
                }

                verified += 1
                await MainActor.run {
                    progress.processedItems = verified
                    progress.discrepanciesFound = discrepancies.count
                }
            }
        }

        return (discrepancies, unverified)
    }

    // MARK: - B2 Scanning (pure function for testability)

    /// A photo the delete keeps (in other albums), as the relink needs it.
    struct SurvivingPhoto: Sendable {
        let sha256: String
        let isEncrypted: Bool
        let sizeBytes: Int64
    }

    /// After a delete removed B2 files: other albums' entries for the surviving
    /// photos that recorded one of them (catalogs written before each entry
    /// recorded its own album's file), relinked to the file at their own album's
    /// path when it is plainly the photo's — unencrypted, the same size, and no
    /// other photo of that album has its name — as a stale-id relink requires.
    /// Anything else is left for the integrity heal.
    ///
    /// Dead: what the delete removed, and what the removed album's entries record
    /// (its files, removed now or by an earlier attempt whose catalog save failed
    /// — repeated, that delete finds nothing left in B2 to remove).
    /// `listAlbum` lists one album's files by name: one call per album, not per
    /// photo — a large album's delete holds the catalog session meanwhile.
    nonisolated static func relinkUpdates(
        after deletedB2FileIds: Set<String>,
        survivors: [SurvivingPhoto],
        catalog: Catalog,
        excludingAlbum removedAlbum: String,
        listAlbum: @Sendable (String) async -> [String: B2FileListing]?
    ) async -> [B2FileIdUpdate] {
        guard !survivors.isEmpty else { return [] }
        let bySHA = Dictionary(survivors.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        var albums: [String: CatalogAlbum] = [:]
        for (y, year) in catalog.years {
            for (m, month) in year.months {
                for (d, day) in month.days {
                    for (name, album) in day.albums { albums["\(y)/\(m)/\(d)/\(name)"] = album }
                }
            }
        }
        var removedIds = Set<String>()
        for image in albums[removedAlbum]?.images ?? [] where bySHA[image.sha256] != nil {
            if let id = image.b2FileId { removedIds.insert(id) }
        }
        let dead = deletedB2FileIds.union(removedIds)   // candidates, confirmed below
        guard !dead.isEmpty else { return [] }

        var targets: [String: [(sha: String, filename: String, dead: String)]] = [:]
        for (key, album) in albums where key != removedAlbum {
            let shasByName = Dictionary(grouping: album.images, by: { $0.filename.lowercased() })
                .mapValues { Set($0.map(\.sha256)) }
            for image in album.images {
                guard let id = image.b2FileId, dead.contains(id),
                      let photo = bySHA[image.sha256], !photo.isEncrypted,
                      shasByName[image.filename.lowercased()]?.count == 1 else { continue }
                targets[key, default: []].append((image.sha256, image.filename, id))
            }
        }
        var listings: [String: [String: B2FileListing]] = [:]
        var listedEvery = true
        for album in targets.keys.sorted() {
            if let files = await listAlbum(album) { listings[album] = files } else { listedEvery = false }
        }
        // A removed album's entry may have recorded another album's live file (one id
        // per photo, before): dead only if no listing shows it. Counted dead anyway,
        // that album was moved off its own file onto another album's.
        let live = Set(listings.values.flatMap { $0.values.map(\.fileId) })
        let confirmedDead = deletedB2FileIds.union(listedEvery ? removedIds.subtracting(live) : [])
        var updates: [B2FileIdUpdate] = []
        for album in targets.keys.sorted() {
            guard let files = listings[album] else { continue }
            for target in targets[album] ?? [] where confirmedDead.contains(target.dead) {
                guard let file = files[target.filename], !confirmedDead.contains(file.fileId),
                      file.contentLength == bySHA[target.sha]?.sizeBytes else { continue }
                updates.append(B2FileIdUpdate(sha256: target.sha, albumPath: album, fileId: file.fileId,
                                              replacing: target.dead))
            }
        }
        return updates
    }

    /// The catalog updates a heal pass's new B2 ids make: each in the entry of the
    /// album whose path the heal used (the snapshot's), replacing the dead id.
    nonisolated static func b2FileIdUpdates(for heals: [HealResult], snapshots: [ImageSnapshot]) -> [B2FileIdUpdate] {
        let snapshotBySHA = Dictionary(snapshots.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        return heals.compactMap { heal in
            guard let fileId = heal.outcome.b2FileIdToRecord, let snapshot = snapshotBySHA[heal.sha256] else { return nil }
            return B2FileIdUpdate(sha256: heal.sha256, albumPath: snapshot.albumPath, fileId: fileId,
                                  replacing: snapshot.b2FileId)
        }
    }

    /// `knownB2FileIds`: every id the catalog records, in any album. Each album's
    /// upload is its own B2 object, but a record keeps one id, so the others were
    /// reported untracked though the catalog lists them.
    nonisolated static func diffB2(
        snapshots: [ImageSnapshot],
        b2Files: [B2FileListing],
        knownB2FileIds: Set<String> = []
    ) -> [Discrepancy] {
        var discrepancies: [Discrepancy] = []

        // Build lookup: fileName -> B2FileListing
        let b2ByName = Dictionary(b2Files.map { ($0.fileName, $0) }, uniquingKeysWith: { _, last in last })

        // Build lookup: b2FileId -> ImageSnapshot
        var snapshotByB2Id: [String: ImageSnapshot] = [:]
        for snapshot in snapshots {
            if let b2Id = snapshot.b2FileId {
                snapshotByB2Id[b2Id] = snapshot
            }
        }

        // Build set of all B2 file IDs referenced by snapshots
        var referencedB2Ids = Set(snapshots.compactMap(\.b2FileId))
        let b2FileIds = Set(b2Files.map(\.fileId))

        // Check: snapshots with b2FileId that B2 doesn't have
        for snapshot in snapshots {
            guard let b2Id = snapshot.b2FileId else { continue }
            if !b2FileIds.contains(b2Id) {
                // Also check by path in case fileId changed
                // B2 stores decoded file names, so use the raw unencoded path
                let expectedPath = "\(snapshot.albumPath)/\(snapshot.filename)"
                if let current = b2ByName[expectedPath] {
                    // The path is there under another id, and the recorded id is gone
                    // (it used to pass as fine, leaving B2 loads failing on the dead
                    // id). For an unencrypted photo whose size matches, it is the
                    // photo's file: relink it. Anything else may be another upload —
                    // the listing shows only a name's latest version — or, encrypted,
                    // another import's bytes under another nonce, so it is reported
                    // missing and the heal re-uploads the local replica, whose bytes
                    // match this record.
                    if !snapshot.isEncrypted, let size = snapshot.sizeBytes, current.contentLength == size {
                        referencedB2Ids.insert(current.fileId)
                        discrepancies.append(Discrepancy(
                            sha256: snapshot.sha256,
                            filename: snapshot.filename,
                            kind: .staleB2FileId(currentFileId: current.fileId,
                                                 recordedFileId: snapshot.b2FileId ?? "")
                        ))
                    } else {
                        discrepancies.append(Discrepancy(
                            sha256: snapshot.sha256,
                            filename: snapshot.filename,
                            kind: .danglingB2FileId
                        ))
                    }
                } else {
                    discrepancies.append(Discrepancy(
                        sha256: snapshot.sha256,
                        filename: snapshot.filename,
                        kind: .danglingB2FileId
                    ))
                }
            }
        }

        // Catalog metadata files managed by CatalogBackupService — not image data
        let catalogMetadataFiles: Set<String> = ["catalog.json", "catalog.json.sha256"]

        // Check: B2 files not referenced by any snapshot
        for b2File in b2Files {
            // Skip PAR2 companion files and catalog metadata
            if b2File.fileName.hasSuffix(".par2") { continue }
            if catalogMetadataFiles.contains(b2File.fileName) { continue }

            if !referencedB2Ids.contains(b2File.fileId), !knownB2FileIds.contains(b2File.fileId) {
                discrepancies.append(Discrepancy(
                    sha256: "",
                    filename: b2File.fileName,
                    kind: .orphanInB2(fileId: b2File.fileId, fileName: b2File.fileName)
                ))
            }
        }

        return discrepancies
    }

    /// Drop B2 findings whose recorded id still exists. `diffB2` works from the
    /// name listing, which shows only each name's latest version, so a recorded
    /// id missing from it — while its path is listed — may be a live older
    /// version, and re-uploading or relinking it would be needless. `exists`
    /// asks B2 (nil: could not tell). A finding is dropped only when B2 says the
    /// recorded id exists; could-not-tell keeps it (a stale one downgraded to
    /// missing, not relinked), so a scan run while B2 is unreachable does not
    /// come back clean. Either way a stale finding's newest file at the path,
    /// not relinked, is reported untracked. With no file at the path the
    /// finding stands.
    nonisolated static func confirmingGone(
        _ discrepancies: [Discrepancy],
        snapshots: [ImageSnapshot],
        b2Files: [B2FileListing],
        exists: @escaping @Sendable (String) async -> Bool?
    ) async -> [Discrepancy] {
        let snapshotBySHA = Dictionary(snapshots.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        let listedPaths = Set(b2Files.map(\.fileName))
        // Which findings need asking: those whose path is listed.
        var toAsk: [(index: Int, id: String)] = []
        for (index, discrepancy) in discrepancies.enumerated() {
            switch discrepancy.kind {
            case .danglingB2FileId, .staleB2FileId:
                if let snapshot = snapshotBySHA[discrepancy.sha256], let id = snapshot.b2FileId,
                   listedPaths.contains("\(snapshot.albumPath)/\(snapshot.filename)") {
                    toAsk.append((index, id))
                }
            default: break
            }
        }
        // A few at a time: after a large album is re-imported there can be
        // thousands, and one at a time took minutes.
        var answers: [Int: Bool?] = [:]
        var next = 0
        while next < toAsk.count {
            let batch = toAsk[next..<min(next + 8, toAsk.count)]
            next += batch.count
            await withTaskGroup(of: (Int, Bool?).self) { group in
                for item in batch { group.addTask { (item.index, await exists(item.id)) } }
                for await (index, answer) in group { answers[index] = answer }
            }
        }
        var kept: [Discrepancy] = []
        for (index, discrepancy) in discrepancies.enumerated() {
            guard let answer = answers[index] else { kept.append(discrepancy); continue }
            // The newest file at the path, which a stale finding would relink: in the
            // catalog nowhere unless that relink happens, so reported as untracked
            // whenever it does not (as before) — else, once a heal re-uploads over
            // it, it is a hidden older version no later scan lists.
            func untrackedCurrent() {
                guard case .staleB2FileId(let current, _) = discrepancy.kind else { return }
                let path = snapshotBySHA[discrepancy.sha256].map { "\($0.albumPath)/\($0.filename)" } ?? ""
                kept.append(Discrepancy(sha256: "", filename: path,
                                        kind: .orphanInB2(fileId: current, fileName: path)))
            }
            // Kept unless B2 says the recorded id exists: "could not tell" (B2 not
            // reachable) used to drop it silently, and a repair scan came back
            // clean while the photo still would not load.
            if answer == nil, case .staleB2FileId = discrepancy.kind {
                // Could not tell: not confirmed stale, so no relink to whatever is at
                // the path — reported missing instead, for the heal to re-upload the
                // local replica, whose bytes match the record.
                kept.append(Discrepancy(sha256: discrepancy.sha256, filename: discrepancy.filename,
                                        kind: .danglingB2FileId))
                untrackedCurrent()
            } else if answer != true {
                kept.append(discrepancy)
            } else {
                // Not stale after all.
                untrackedCurrent()
            }
        }
        return kept
    }

    // MARK: - Repair

    func repairCorruptedFiles(
        discrepancies: [Discrepancy],
        snapshots: [ImageSnapshot],
        volumes: [VolumeSnapshot],
        keyring: EncryptionKeyring = .empty,
        progress: ReconciliationProgress
    ) async -> [RepairResult] {
        let hashMismatches = discrepancies.filter {
            if case .hashMismatch = $0.kind { return true }
            return false
        }

        guard !hashMismatches.isEmpty else { return [] }

        await MainActor.run {
            progress.phase = .repairing
            progress.totalItems = hashMismatches.count
            progress.processedItems = 0
        }

        let snapshotsByHash = Dictionary(snapshots.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0) })
        let redundancy = RedundancyService()
        var results: [RepairResult] = []

        for (index, discrepancy) in hashMismatches.enumerated() {
            guard case .hashMismatch(let corruptedVolumeID, let expectedHash, _) = discrepancy.kind,
                  let corruptedVolume = volumeMap[corruptedVolumeID],
                  let snapshot = snapshotsByHash[discrepancy.sha256] else {
                results.append(RepairResult(
                    sha256: discrepancy.sha256,
                    filename: discrepancy.filename,
                    volumeID: "",
                    outcome: .failed("Missing snapshot or volume data")
                ))
                await MainActor.run { progress.processedItems = index + 1 }
                continue
            }

            // Find the corrupted file's relative path on the volume
            let corruptedLocation = snapshot.storageLocations.first { $0.volumeID == corruptedVolumeID }
            guard let relativePath = corruptedLocation?.relativePath else {
                results.append(RepairResult(
                    sha256: discrepancy.sha256,
                    filename: discrepancy.filename,
                    volumeID: corruptedVolumeID,
                    outcome: .failed("No storage location found for volume")
                ))
                await MainActor.run { progress.processedItems = index + 1 }
                continue
            }

            let corruptedURL = corruptedVolume.mountURL.appendingPathComponent(relativePath)

            // Defense in depth: a repair writes to corruptedURL; refuse if a tampered
            // catalog's relativePath resolves outside the volume root.
            guard corruptedURL.isDescendant(of: corruptedVolume.mountURL) else {
                results.append(RepairResult(
                    sha256: discrepancy.sha256,
                    filename: discrepancy.filename,
                    volumeID: corruptedVolumeID,
                    outcome: .failed("Storage path resolves outside the volume")
                ))
                await MainActor.run { progress.processedItems = index + 1 }
                continue
            }

            // Strategy 1: Copy from a healthy volume
            var repaired = false
            for location in snapshot.storageLocations where location.volumeID != corruptedVolumeID {
                guard let sourceVolume = volumeMap[location.volumeID] else { continue }
                let sourceURL = sourceVolume.mountURL.appendingPathComponent(location.relativePath)
                guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }

                // Verify the source is actually healthy: an encrypted photo's by
                // decrypting it (its ciphertext never hashes to `expectedHash`).
                if snapshot.isEncrypted {
                    guard let data = try? Data(contentsOf: sourceURL),
                          keyring.verifies(data, for: snapshot) == true else { continue }
                } else {
                    guard let sourceHash = try? await hasher.sha256(of: sourceURL),
                          sourceHash == expectedHash else { continue }
                }

                // Replace corrupted file with healthy copy
                do {
                    let data = try Data(contentsOf: sourceURL)
                    try data.write(to: corruptedURL, options: .atomic)
                    results.append(RepairResult(
                        sha256: discrepancy.sha256,
                        filename: discrepancy.filename,
                        volumeID: corruptedVolumeID,
                        outcome: .copiedFromVolume(location.volumeID)
                    ))
                    repaired = true
                    break
                } catch {
                    continue
                }
            }

            // Strategy 2: PAR2 repair
            if !repaired && !snapshot.par2Filename.isEmpty {
                let par2URL = corruptedURL.deletingLastPathComponent()
                    .appendingPathComponent(snapshot.par2Filename)

                if FileManager.default.fileExists(atPath: par2URL.path) {
                    do {
                        if let repairedData = try redundancy.repair(
                            par2URL: par2URL,
                            corruptedFileURL: corruptedURL
                        ), !snapshot.isEncrypted || keyring.verifies(repairedData, for: snapshot) == true {
                            try repairedData.write(to: corruptedURL, options: .atomic)
                            results.append(RepairResult(
                                sha256: discrepancy.sha256,
                                filename: discrepancy.filename,
                                volumeID: corruptedVolumeID,
                                outcome: .repairedViaPAR2
                            ))
                            repaired = true
                        }
                    } catch {
                        // PAR2 repair failed — fall through to unrecoverable
                    }
                }
            }

            if !repaired {
                results.append(RepairResult(
                    sha256: discrepancy.sha256,
                    filename: discrepancy.filename,
                    volumeID: corruptedVolumeID,
                    outcome: .failed("No healthy copy available and PAR2 repair failed")
                ))
            }

            await MainActor.run { progress.processedItems = index + 1 }
        }

        return results
    }

    // MARK: - Heal (restore missing replicas across storage targets)

    /// Discrepancies `healReplicas` acts on: a replica that should exist and does
    /// not, or a B2 id to relink. Callers check for any before taking the catalog
    /// session for a heal.
    nonisolated static func isHealable(_ discrepancy: Discrepancy) -> Bool {
        switch discrepancy.kind {
        case .danglingLocation, .danglingB2FileId, .staleB2FileId, .b2Undecryptable: return true
        default: return false
        }
    }

    /// Restore files that are present in one storage target but missing from
    /// another, fanning each recovered file back out so every target that should
    /// hold it does. Handles `.danglingLocation` (missing from a volume) and
    /// `.danglingB2FileId` (missing from B2). This is pure file I/O + B2; the only
    /// catalog mutation needed — a new B2 fileId after re-upload — is handed back to
    /// the caller via `.restoredToB2(newFileId:)` for an on-MainActor write-back.
    func healReplicas(
        discrepancies: [Discrepancy],
        snapshots: [ImageSnapshot],
        volumes: [VolumeSnapshot],
        b2Credentials: B2Credentials?,
        keyring: EncryptionKeyring = .empty,
        progress: ReconciliationProgress
    ) async -> [HealResult] {
        let healable = discrepancies.filter(Self.isHealable)
        guard !healable.isEmpty else { return [] }

        await MainActor.run {
            progress.phase = .healing
            progress.totalItems = healable.count
            progress.processedItems = 0
        }

        // The snapshots are read inside the catalog session, after the wait for it:
        // a sync may have changed a record since the scan (another Mac's re-import,
        // encrypted, say). A stale id is relinked only while the record still holds
        // the id the scan found dead, unencrypted — stamped, a relink onto a changed
        // record beat its newer version on every Mac.
        let recordedBySHA = Dictionary(snapshots.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        func stillStale(_ discrepancy: Discrepancy, recorded: String) -> Bool {
            guard let snapshot = recordedBySHA[discrepancy.sha256] else { return false }
            return !snapshot.isEncrypted && snapshot.b2FileId == recorded
        }
        // A stale B2 fileId is replaced by the live one for the rest of the pass, so
        // a volume restored from B2 in it downloads the file that exists.
        var liveB2Ids: [String: String] = [:]
        for discrepancy in healable {
            if case .staleB2FileId(let current, let recorded) = discrepancy.kind, stillStale(discrepancy, recorded: recorded) {
                liveB2Ids[discrepancy.sha256] = current
            }
        }
        let snapshotsByHash = Dictionary(
            snapshots.map { snapshot in (snapshot.sha256, liveB2Ids[snapshot.sha256].map(snapshot.with(b2FileId:)) ?? snapshot) },
            uniquingKeysWith: { first, _ in first }
        )
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0) })
        var results: [HealResult] = []

        for (index, discrepancy) in healable.enumerated() {
            if let snapshot = snapshotsByHash[discrepancy.sha256] {
                switch discrepancy.kind {
                case .danglingLocation(let volumeID):
                    results.append(await healVolume(volumeID: volumeID, snapshot: snapshot, volumeMap: volumeMap,
                                                    b2Credentials: b2Credentials, keyring: keyring))
                case .danglingB2FileId, .b2Undecryptable:
                    results.append(await healB2(snapshot: snapshot, volumeMap: volumeMap,
                                                b2Credentials: b2Credentials, keyring: keyring))
                case .staleB2FileId(let currentFileId, let recorded):
                    // Already in B2: record the live id, upload nothing.
                    let outcome: HealResult.Outcome = stillStale(discrepancy, recorded: recorded)
                        ? .relinkedB2(fileId: currentFileId)
                        : .failed("Changed since the scan; scan again")
                    results.append(HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: outcome))
                default:
                    break
                }
            } else {
                results.append(HealResult(sha256: discrepancy.sha256, filename: discrepancy.filename, outcome: .failed("No catalog entry for image")))
            }
            await MainActor.run { progress.processedItems = index + 1 }
        }

        return results
    }

    /// Restore a file missing from `targetVolumeID` — from a healthy sibling
    /// volume if one holds it, otherwise by downloading from B2.
    private func healVolume(
        volumeID targetVolumeID: String,
        snapshot: ImageSnapshot,
        volumeMap: [String: VolumeSnapshot],
        b2Credentials: B2Credentials?,
        keyring: EncryptionKeyring
    ) async -> HealResult {
        func fail(_ reason: String) -> HealResult {
            HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: .failed(reason))
        }

        guard let targetVolume = volumeMap[targetVolumeID] else {
            return fail("Target volume not connected")
        }
        guard let targetLocation = snapshot.storageLocations.first(where: { $0.volumeID == targetVolumeID }) else {
            return fail("No recorded path for target volume")
        }
        let targetURL = targetVolume.mountURL.appendingPathComponent(targetLocation.relativePath)
        // Defense in depth: a tampered catalog relativePath must not write outside the volume.
        guard targetURL.isDescendant(of: targetVolume.mountURL) else {
            return fail("Storage path resolves outside the volume")
        }
        let targetDir = targetURL.deletingLastPathComponent()

        // Source 1: a sibling volume that already holds the file.
        for location in snapshot.storageLocations where location.volumeID != targetVolumeID {
            guard let sourceVolume = volumeMap[location.volumeID] else { continue }
            let sourceURL = sourceVolume.mountURL.appendingPathComponent(location.relativePath)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }
            if !snapshot.isEncrypted {
                guard let sourceHash = try? await hasher.sha256(of: sourceURL),
                      sourceHash == snapshot.sha256 else { continue }
            } else if let data = try? Data(contentsOf: sourceURL), keyring.verifies(data, for: snapshot) == false {
                continue   // doesn't decrypt with the photo's key: not its bytes
            }
            do {
                try Self.writeAtomicCopy(from: sourceURL, to: targetURL)
                Self.restorePAR2BetweenVolumes(snapshot: snapshot, sourceDir: sourceURL.deletingLastPathComponent(), targetDir: targetDir)
                return HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: .restoredToVolume(volumeID: targetVolumeID, source: .volume(location.volumeID)))
            } catch { continue }
        }

        // Source 2: B2. Stored bytes mirror the on-volume representation (ciphertext
        // when encrypted), so they can be written straight to the volume path.
        if let credentials = b2Credentials, let fileId = snapshot.b2FileId {
            do {
                let data = try await b2Service.downloadFile(fileId: fileId, credentials: credentials)
                if !snapshot.isEncrypted, Self.hexSHA256(data) != snapshot.sha256 {
                    return fail("B2 copy failed integrity check")
                }
                if keyring.verifies(data, for: snapshot) == false {
                    return fail("B2 copy doesn't decrypt with the photo's key")
                }
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                try data.write(to: targetURL, options: .atomic)
                await restorePAR2FromB2(snapshot: snapshot, targetDir: targetDir, credentials: credentials)
                return HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: .restoredToVolume(volumeID: targetVolumeID, source: .b2))
            } catch {
                return fail("B2 restore failed: \(error.localizedDescription)")
            }
        }

        return fail("No healthy source available")
    }

    /// Restore a file missing from B2 by re-uploading from a healthy local replica.
    private func healB2(
        snapshot: ImageSnapshot,
        volumeMap: [String: VolumeSnapshot],
        b2Credentials: B2Credentials?,
        keyring: EncryptionKeyring
    ) async -> HealResult {
        func fail(_ reason: String) -> HealResult {
            HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: .failed(reason))
        }
        guard let credentials = b2Credentials else { return fail("B2 not configured") }

        for location in snapshot.storageLocations {
            guard let sourceVolume = volumeMap[location.volumeID] else { continue }
            let sourceURL = sourceVolume.mountURL.appendingPathComponent(location.relativePath)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }
            if !snapshot.isEncrypted {
                guard let sourceHash = try? await hasher.sha256(of: sourceURL),
                      sourceHash == snapshot.sha256 else { continue }
            } else if let data = try? Data(contentsOf: sourceURL), keyring.verifies(data, for: snapshot) == false {
                continue   // doesn't decrypt with the photo's key: re-uploading it would not help
            }
            do {
                let remotePath = "\(snapshot.albumPath)/\(snapshot.filename)"
                let newFileId = try await b2Service.uploadImage(
                    fileURL: sourceURL,
                    remotePath: remotePath,
                    sha256: snapshot.sha256,
                    credentials: credentials
                )
                await uploadPAR2ToB2(snapshot: snapshot, sourceDir: sourceURL.deletingLastPathComponent(), credentials: credentials)
                return HealResult(sha256: snapshot.sha256, filename: snapshot.filename, outcome: .restoredToB2(newFileId: newFileId, source: .volume(location.volumeID)))
            } catch { continue }
        }
        return fail("No healthy local replica to re-upload")
    }

    // MARK: - Heal helpers

    private nonisolated static func writeAtomicCopy(from source: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try Data(contentsOf: source)
        try data.write(to: dest, options: .atomic)
    }

    private nonisolated static func hexSHA256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Mirror PAR2 companions from a healthy volume dir into the target volume dir.
    private nonisolated static func restorePAR2BetweenVolumes(snapshot: ImageSnapshot, sourceDir: URL, targetDir: URL) {
        let indexName = snapshot.par2Filename.isEmpty ? snapshot.filename + ".par2" : snapshot.par2Filename
        let fm = FileManager.default
        for companion in RedundancyService.companionFiles(forIndex: indexName, in: sourceDir) {
            let dest = targetDir.appendingPathComponent(companion.lastPathComponent)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.copyItem(at: companion, to: dest)
        }
    }

    /// Download PAR2 companions for `snapshot` from B2 into `targetDir`.
    private func restorePAR2FromB2(snapshot: ImageSnapshot, targetDir: URL, credentials: B2Credentials) async {
        let indexName = snapshot.par2Filename.isEmpty ? snapshot.filename + ".par2" : snapshot.par2Filename
        let baseName = String(indexName.dropLast(5)) // drop ".par2"
        let prefix = "\(snapshot.albumPath)/\(baseName)"
        guard let listings = try? await b2Service.listAllFiles(bucketId: credentials.bucketId, credentials: credentials, prefix: prefix) else { return }
        let fm = FileManager.default
        for listing in listings {
            let name = listing.fileName.split(separator: "/").last.map(String.init) ?? listing.fileName
            let isIndex = name == indexName
            let isVol = name.hasPrefix(baseName + ".vol") && name.hasSuffix(".par2")
            guard isIndex || isVol else { continue }
            let dest = targetDir.appendingPathComponent(name)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            if let data = try? await b2Service.downloadFile(fileId: listing.fileId, credentials: credentials) {
                try? data.write(to: dest, options: .atomic)
            }
        }
    }

    /// Re-upload PAR2 companions for `snapshot` from a local volume dir to B2.
    private func uploadPAR2ToB2(snapshot: ImageSnapshot, sourceDir: URL, credentials: B2Credentials) async {
        let indexName = snapshot.par2Filename.isEmpty ? snapshot.filename + ".par2" : snapshot.par2Filename
        for companion in RedundancyService.companionFiles(forIndex: indexName, in: sourceDir) {
            let remoteName = "\(snapshot.albumPath)/\(companion.lastPathComponent)"
            if let exists = try? await b2Service.fileExists(fileName: remoteName, bucketId: credentials.bucketId, credentials: credentials), exists {
                continue
            }
            _ = try? await b2Service.uploadImage(fileURL: companion, remotePath: remoteName, sha256: "", credentials: credentials)
        }
    }
}
