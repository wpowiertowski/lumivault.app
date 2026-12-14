import Foundation
import SwiftData
import AppKit
import ImageIO
import CryptoKit
import UniformTypeIdentifiers
import os

/// Which optional pipeline phases are active for one import, and therefore where
/// each stage forwards its items.
///
/// Every stage sends to the *next enabled* stage, so a disabled phase must be
/// skipped over rather than fed. Keeping that routing as a pure function makes it
/// testable across all 16 combinations; expressed inline it was a nested ternary
/// chain per stage, where a mistake sends items into a channel nobody consumes and
/// the import wedges on backpressure instead of failing.
nonisolated struct PipelinePhases: Sendable {
    let encryption: Bool
    let par2: Bool
    let copy: Bool
    let upload: Bool

    /// Stages that can receive items. Conversion is upstream of hashing and always
    /// forwards there; cataloging is the terminal sink and always runs.
    enum Stage: Sendable, Equatable {
        case hashing, encryption, par2, copy, upload, catalog
    }

    /// The optional stages, in pipeline order.
    private static let optionalOrder: [Stage] = [.encryption, .par2, .copy, .upload]

    /// Whether `stage` runs for this import. Hashing and cataloging always do.
    func isEnabled(_ stage: Stage) -> Bool {
        switch stage {
        case .encryption: encryption
        case .par2: par2
        case .copy: copy
        case .upload: upload
        case .hashing, .catalog: true
        }
    }

    /// Where `stage` forwards its output: the next enabled stage, or the catalog
    /// sink when nothing downstream is active.
    func next(after stage: Stage) -> Stage {
        let order = Self.optionalOrder
        let start: Int
        if let index = order.firstIndex(of: stage) {
            start = index + 1
        } else {
            // `.hashing` feeds the whole optional chain; `.catalog` is terminal.
            guard stage != .catalog else { return .catalog }
            start = 0
        }
        for candidate in order[start...] where isEnabled(candidate) {
            return candidate
        }
        return .catalog
    }
}

/// Wrapper to pass MainActor-isolated values into Task closures
/// where the compiler can't prove isolation safety. Always read `.value`
/// from inside `MainActor.run { … }`.
private struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
}

/// Mutable dictionary wrapper that is @unchecked Sendable.
/// All access must be on @MainActor.
private final class RecordLookup: @unchecked Sendable {
    var records: [String: ImageRecord] = [:]
    subscript(sha256: String) -> ImageRecord? {
        get { records[sha256] }
        set { records[sha256] = newValue }
    }
}

/// Tracks which stored filename is owned by which sha256 within the import's
/// target album. Apple Photos lets two genuinely distinct assets (different
/// edits/crops → different sha256) share one `originalFilename`; LumiVault keys
/// storage paths (volume file, B2 key, PAR2 companions) off the filename, so
/// without disambiguation they collide on a single slot. This registry lets the
/// hashing stage give the *second* asset a deterministic, content-derived suffix.
/// Lowercased keys also catch case-only differences on case-insensitive volumes.
/// Accessed only on @MainActor, like RecordLookup.
private final class FilenameRegistry: @unchecked Sendable {
    /// lowercased stored filename -> sha256 that owns it
    var owners: [String: String] = [:]
    /// Names two different photos of the album already share (from before
    /// duplicates claimed their names): which one's file is at the path isn't
    /// known, so no duplicate is copied or uploaded there.
    var contested: Set<String> = []
    /// Existing album records are read in once, lazily, on first use.
    var seeded = false
}

/// Sendable view of a resolved import-target volume — captures only the
/// scalar fields the off-main copy stage needs. The companion `VolumeRecord`
/// references stay behind a separate `UnsafeSendable` so post-loop cleanup
/// (lastSyncedAt) can hop back to MainActor.
private struct ResolvedVolume: Sendable {
    let volumeID: String
    let label: String
    let url: URL
}

/// Import coordinator that pipelines images through phases so that
/// already-converted images can hash while later images still convert, etc.
///
/// Pipeline topology (phases skipped when disabled):
///   Import -> Conversion -> Hashing/Dedup -> Encryption -> PAR2 -> Copy -> Upload -> Catalog
///
/// All non-terminal stages run as `Task.detached` calling `nonisolated async`
/// methods on this coordinator. Heavy CPU/GPU/I/O work runs on the cooperative
/// pool; SwiftData mutations and `progress` updates hop to MainActor via
/// `MainActor.run { … }`. The catalog sink stays on MainActor because it does
/// dense SwiftData mutation per item.
class PipelinedImportCoordinator: @unchecked Sendable {
    private let photosService = PhotosImportService()
    private let hasher = HasherService()
    private let thumbnailService = ThumbnailService()
    private let redundancyService = RedundancyService()
    private let b2Service: B2Service
    private let catalogService: CatalogService
    private let encryptionService: EncryptionService

    /// Where the pipeline persists `catalog.json` when an import completes.
    ///
    /// Injected rather than read from `Constants.Paths.resolvedCatalogURL` at the
    /// save site. An import writes the catalog unconditionally — it does not matter
    /// which volumes were targeted, or that the caller supplied its own
    /// `CatalogService` — so with the global path baked in, *any* test that runs an
    /// import overwrites the real `~/Pictures/LumiVault/catalog.json` with its own
    /// two-file test catalog. Routing the destination copies of the files to a temp
    /// volume is not enough; the catalog save has to be redirected too.
    private let catalogURL: URL

    /// Saves the catalog in place of a plain save to `catalogURL`. The app passes
    /// `SyncCoordinator.saveCatalog(from:)`, which refuses to recreate a catalog
    /// that went missing mid-import (its folder deleted, its disk ejected): the
    /// plain save created the folder again and wrote a catalog holding only what
    /// the import had loaded and added.
    private let saveCatalog: (@MainActor (CatalogService) async throws -> Void)?

    /// `b2Service` is injectable so tests can drive the upload stage against a
    /// stubbed URLSession; production always uses the default.
    init(
        catalogService: CatalogService,
        encryptionService: EncryptionService,
        catalogURL: URL = Constants.Paths.resolvedCatalogURL,
        saveCatalog: (@MainActor (CatalogService) async throws -> Void)? = nil,
        b2Service: B2Service = B2Service()
    ) {
        self.b2Service = b2Service
        self.catalogService = catalogService
        self.encryptionService = encryptionService
        self.catalogURL = catalogURL
        self.saveCatalog = saveCatalog
    }

    private func persistCatalog() async throws {
        if let saveCatalog {
            try await saveCatalog(catalogService)
        } else {
            try await catalogService.save(to: catalogURL)
        }
    }

    func importAlbum(
        photosAlbumId: String,
        settings: ImportSettings,
        modelContext: ModelContext,
        progress: PhotosImportProgress
    ) async throws {
        // Before any export from Photos (an iCloud download, maybe), not after.
        if settings.encryptFiles, await !encryptionService.isKeyAvailable {
            throw EncryptionKeyLockedError()
        }
        let staging = try makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }

        let healthCallback: @Sendable (PipelineHealth) -> Void = { health in
            Task { @MainActor in progress.health = health }
        }
        let assetStream = try await photosService.importAlbumStreaming(
            albumId: photosAlbumId,
            to: staging,
            callbacks: PhotosImportCallbacks(health: healthCallback),
            includeVideos: settings.includeVideos
        ) { current, total in
            Task { @MainActor in
                progress.currentFile = current
                progress.totalFiles = total
            }
        }

        try await runImportPipeline(
            assetStream: assetStream,
            staging: staging,
            photosAlbumId: photosAlbumId,
            settings: settings,
            modelContext: modelContext,
            progress: progress
        )
    }

    /// Run the full pipeline against a set of file URLs (drag&drop / file picker).
    /// No Photos library involvement: assets are taken as-is, and the resulting
    /// album record does not carry a `photosAlbumLocalIdentifier`.
    func importFiles(
        urls: [URL],
        settings: ImportSettings,
        modelContext: ModelContext,
        progress: PhotosImportProgress
    ) async throws {
        let staging = try makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }

        let totalFiles = urls.count
        await MainActor.run {
            progress.totalFiles = totalFiles
            progress.currentFile = 0
        }

        let (stream, continuation) = AsyncStream.makeStream(of: ImportResult.self)
        let urlsBox = urls
        let feedTask = Task.detached(priority: .userInitiated) {
            for (index, url) in urlsBox.enumerated() {
                if Task.isCancelled { break }
                let isVideo = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) ?? false
                let asset = ImportedAsset(
                    fileURL: url,
                    originalFilename: url.lastPathComponent,
                    creationDate: nil,
                    phAssetLocalIdentifier: nil,
                    mediaType: isVideo ? .video : .image
                )
                continuation.yield(.success(asset))
                await MainActor.run {
                    progress.currentFile = index + 1
                }
            }
            continuation.finish()
        }
        defer { feedTask.cancel() }

        try await runImportPipeline(
            assetStream: stream,
            staging: staging,
            photosAlbumId: nil,
            settings: settings,
            modelContext: modelContext,
            progress: progress
        )
    }

    private func makeStagingDirectory() throws -> URL {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    private func runImportPipeline(
        assetStream: AsyncStream<ImportResult>,
        staging: URL,
        photosAlbumId: String?,
        settings: ImportSettings,
        modelContext: ModelContext,
        progress: PhotosImportProgress
    ) async throws {
        let cancelFlag = OSAllocatedUnfairLock(initialState: false)

        // Determine active phases
        let needsConversion = settings.imageFormat != .original || settings.maxDimension != .original
        // The keys, read once, together: everything below runs with these, so a lock
        // mid-import can't leave the encryption stage wired with nothing running it.
        // `encKeys` holds every unlocked key: an archived photo coming through again
        // is encrypted with the key its record names, which may not be the current one.
        let (encKey, encKeyId, encKeys) = await encryptionService.keySnapshot
        // Asked to encrypt with the key locked: refused, not imported unencrypted
        // (it did that silently, while the user believed the files encrypted).
        if settings.encryptFiles && encKey == nil {
            throw EncryptionKeyLockedError()
        }
        let needsEncryption = settings.encryptFiles
        // The stage also reproduces an encrypted duplicate's stored bytes under its
        // record's key, so it runs whenever any key is unlocked, even when this import
        // leaves its new photos unencrypted (an album that isn't encrypted taking a
        // photo archived encrypted elsewhere). Skipped, that photo was left out.
        let runsEncryptionStage = !encKeys.isEmpty   // this Mac's key is among them when unlocked
        let needsPAR2 = settings.generatePAR2
        let needsUpload = settings.uploadToB2 && settings.b2Credentials != nil

        // Resolve copy destinations up front — the channel wiring below depends on them.
        // Images are archived only to the selected volumes (and B2); the library holds just
        // the catalog. When no volume is reachable and B2 is off, the library steps in as a
        // fallback destination so files still land somewhere durable — the import UI warns
        // and gets the user's consent before this case is reached.
        var resolvedVolumes: [ResolvedVolume] = []
        var volumeRecords: [(volumeID: String, record: VolumeRecord)] = []
        let volumeDescriptor = FetchDescriptor<VolumeRecord>()
        let allVolumes = try modelContext.fetch(volumeDescriptor)
        for vol in allVolumes where settings.targetVolumeIDs.contains(vol.volumeID) {
            do {
                let (url, refreshed) = try BookmarkResolver.resolveAccessAndRefresh(vol.bookmarkData)
                if let refreshed { vol.bookmarkData = refreshed }
                resolvedVolumes.append(ResolvedVolume(volumeID: vol.volumeID, label: vol.label, url: url))
                volumeRecords.append((vol.volumeID, vol))
            } catch {
                progress.errors.append("Cannot access volume: \(vol.label) — \(error.localizedDescription)")
            }
        }
        if resolvedVolumes.isEmpty && !needsUpload {
            StorageResolver.ensureLibraryExists()
            resolvedVolumes = [ResolvedVolume(
                volumeID: Constants.Storage.libraryVolumeID,
                label: Constants.Storage.libraryLabel,
                url: Constants.Paths.libraryURL
            )]
        }
        let needsCopy = !resolvedVolumes.isEmpty

        await MainActor.run {
            progress.phase = .importing
            progress.activeStages = []
        }

        // Create channels
        let conversionCh = AsyncChannel<PipelineItem>(bufferSize: 4)
        let hashingCh = AsyncChannel<PipelineItem>(bufferSize: needsConversion ? 4 : 8)
        let encryptionCh = AsyncChannel<PipelineItem>(bufferSize: 4)
        let par2Ch = AsyncChannel<PipelineItem>(bufferSize: 2)
        let copyCh = AsyncChannel<PipelineItem>(bufferSize: 4)
        let uploadCh = AsyncChannel<PipelineItem>(bufferSize: 4)
        let catalogCh = AsyncChannel<PipelineItem>(bufferSize: 4)

        // Wire channels: each phase sends to the next active phase. The routing
        // itself lives in `PipelinePhases` so it can be unit-tested across every
        // combination of enabled phases — a mis-wired hand-rolled ternary chain
        // silently drops items into a stage nobody is consuming.
        let phases = PipelinePhases(
            encryption: runsEncryptionStage,
            par2: needsPAR2,
            copy: needsCopy,
            upload: needsUpload
        )
        func channel(for stage: PipelinePhases.Stage) -> AsyncChannel<PipelineItem> {
            switch stage {
            case .hashing: hashingCh
            case .encryption: encryptionCh
            case .par2: par2Ch
            case .copy: copyCh
            case .upload: uploadCh
            case .catalog: catalogCh
            }
        }
        let postConversion = hashingCh
        let postHashing = channel(for: phases.next(after: .hashing))
        let postEncryption = channel(for: phases.next(after: .encryption))
        let postPAR2 = channel(for: phases.next(after: .par2))
        let postCopy = channel(for: phases.next(after: .copy))
        let postUpload = catalogCh

        // Pre-fetch near-duplicate candidates
        var nearDuplicateCandidates: [(sha256: String, filename: String, hash: Data)] = []
        if settings.detectNearDuplicates {
            let allDescriptor = FetchDescriptor<ImageRecord>(
                predicate: #Predicate { $0.perceptualHash != nil }
            )
            if let candidates = try? modelContext.fetch(allDescriptor) {
                nearDuplicateCandidates = candidates.compactMap { candidate in
                    guard let hash = candidate.perceptualHash else { return nil }
                    return (candidate.sha256, candidate.filename, hash)
                }
            }
        }

        // Wrap non-Sendable values for Task capture. Always read inside MainActor.run.
        let ctx = UnsafeSendable(value: modelContext)
        let volRecordsBox = UnsafeSendable(value: volumeRecords)

        // Collect all channels so we can cancel them all on teardown
        let allChannels: [any CancellableChannel] = [
            conversionCh, hashingCh, encryptionCh, par2Ch, copyCh, uploadCh, catalogCh
        ]

        // Shared lookup from sha256 → live ImageRecord. Populated during hashing,
        // used by all downstream stages instead of PersistentIdentifier lookups
        // (which fail for unsaved/temporary records). All access is on @MainActor.
        let recordsBySHA = RecordLookup()
        // Tracks stored filenames within the target album so two distinct assets
        // that share an originalFilename get disambiguated instead of colliding.
        let filenameRegistry = FilenameRegistry()
        let candidatesLock = OSAllocatedUnfairLock(initialState: nearDuplicateCandidates)

        // Shared byte budget across the two memory-heavy stages (encryption and
        // GPU PAR2). Bounds how many large videos' buffers can coexist so a batch
        // of big files can't stack into a multi-GB peak that wedges the import.
        let memoryBudget = MemoryBudgetSemaphore(capacity: Constants.Media.importMemoryBudget)

        // MARK: - Stage launches
        // Each stage runs detached on the cooperative pool. Heavy CPU/GPU/I/O work
        // runs off-main; only progress + SwiftData touches hop to MainActor.
        let firstChannel = needsConversion ? conversionCh : hashingCh
        let feedTask = Task.detached(priority: .userInitiated) { [self] in
            await self.runFeedStage(
                assetStream: assetStream,
                firstChannel: firstChannel,
                settings: settings,
                progress: progress
            )
        }

        var conversionTask: Task<Void, Never>?
        if needsConversion {
            conversionTask = Task.detached(priority: .userInitiated) { [self] in
                await self.runConversionStage(
                    inputCh: conversionCh,
                    outputCh: postConversion,
                    settings: settings,
                    staging: staging,
                    progress: progress
                )
            }
        }

        let hashTask = Task.detached(priority: .userInitiated) { [self] in
            await self.runHashStage(
                inputCh: hashingCh,
                outputCh: postHashing,
                settings: settings,
                ctx: ctx,
                recordsBySHA: recordsBySHA,
                filenameRegistry: filenameRegistry,
                candidatesLock: candidatesLock,
                progress: progress
            )
        }

        var encryptionTask: Task<Void, Never>?
        if runsEncryptionStage {
            encryptionTask = Task.detached(priority: .userInitiated) { [self] in
                await self.runEncryptionStage(
                    inputCh: encryptionCh,
                    outputCh: postEncryption,
                    staging: staging,
                    encryptsNewPhotos: needsEncryption,
                    encKey: encKey,
                    encKeyId: encKeyId,
                    encKeys: encKeys,
                    recordsBySHA: recordsBySHA,
                    memoryBudget: memoryBudget,
                    progress: progress
                )
            }
        }

        var par2Task: Task<Void, Never>?
        if needsPAR2 {
            par2Task = Task.detached(priority: .userInitiated) { [self] in
                await self.runPAR2Stage(
                    inputCh: par2Ch,
                    outputCh: postPAR2,
                    staging: staging,
                    cancelFlag: cancelFlag,
                    recordsBySHA: recordsBySHA,
                    memoryBudget: memoryBudget,
                    progress: progress
                )
            }
        }

        var copyTask: Task<Void, Never>?
        if needsCopy {
            copyTask = Task.detached(priority: .userInitiated) { [self] in
                await self.runCopyStage(
                    inputCh: copyCh,
                    outputCh: postCopy,
                    staging: staging,
                    settings: settings,
                    resolvedVolumes: resolvedVolumes,
                    volumeRecords: volRecordsBox,
                    recordsBySHA: recordsBySHA,
                    progress: progress
                )
            }
        }

        // The B2 file ids this album's catalog entries record, by sha256: a photo
        // in several albums has a file at each album's path, and the record keeps
        // one id — not necessarily this album's.
        let albumB2Ids: [String: String] = needsUpload
            ? await Self.b2FileIds(inAlbum: settings, of: catalogService.currentCatalog())
            : [:]
        var uploadTask: Task<Void, Never>?
        if needsUpload, let credentials = settings.b2Credentials {
            uploadTask = Task.detached(priority: .userInitiated) { [self] in
                await self.runUploadStage(
                    inputCh: uploadCh,
                    outputCh: postUpload,
                    staging: staging,
                    settings: settings,
                    credentials: credentials,
                    recordsBySHA: recordsBySHA,
                    albumB2Ids: albumB2Ids,
                    memoryBudget: memoryBudget,
                    progress: progress
                )
            }
        }

        // Collect all pipeline tasks for cancellation
        let pipelineTasks: [Task<Void, Never>] = [
            feedTask, conversionTask, hashTask, encryptionTask,
            par2Task, copyTask, uploadTask
        ].compactMap { $0 }

        // MARK: - Catalog (final sink) — awaited to completion
        // Stays on MainActor: dense SwiftData mutation per item.
        let catalogSinkTask = Task { @MainActor [ctx, settings] in
            let modelContext = ctx.value
            let albumName = settings.albumName
            let albumYear = settings.year
            let albumMonth = settings.month
            let albumDay = settings.day
            let albumRecord: AlbumRecord
            let isNewAlbum: Bool
            if let existing = AlbumRecord.existing(name: albumName, year: albumYear, month: albumMonth,
                                                   day: albumDay, in: modelContext) {
                albumRecord = existing
                isNewAlbum = false
            } else {
                albumRecord = AlbumRecord(
                    name: settings.albumName,
                    year: settings.year,
                    month: settings.month,
                    day: settings.day,
                    photosAlbumLocalIdentifier: photosAlbumId
                )
                modelContext.insert(albumRecord)
                isNewAlbum = true
            }
            // Backfill identifier on legacy albums on re-import.
            // Skip for non-Photos imports (drag&drop) to avoid clobbering with nil.
            if albumRecord.photosAlbumLocalIdentifier == nil, let photosAlbumId {
                albumRecord.photosAlbumLocalIdentifier = photosAlbumId
            }

            var encryptedSizes: [String: Int64] = [:]
            var catalogItemCount = 0
            // B2 files found or uploaded at this album's path for photos it already
            // listed: its entries record them (an `addImage` of a listed photo
            // changes nothing, so the id stayed on this Mac's record only, and the
            // next hydration erased it).
            var b2Updates: [B2FileIdUpdate] = []
            let albumKey = "\(albumYear)/\(albumMonth)/\(albumDay)/\(albumName)"

            progress.phase = .cataloging
            progress.activeStages.insert(.cataloging)

            for await item in catalogCh.stream {
                await catalogCh.consumed()

                // Stop processing if cancelled — break immediately instead of draining buffer
                if Task.isCancelled { break }

                guard let snap = item.snapshot else {
                    // Item has no snapshot — hash phase failed or was skipped.
                    // The error should already be in progress.errors from the hash phase,
                    // but track the drop so the completion screen can reconcile counts.
                    progress.filesDropped += 1
                    if item.error == nil {
                        progress.errors.append("Import failed: \(item.originalFilename) — unable to process file")
                    }
                    continue
                }

                if let encSize = item.encryptedSize {
                    encryptedSizes[snap.sha256] = encSize
                }

                // A duplicate that got no copy at this album's path joins the album
                // only if it's already listed there. Listed without one, deleting it
                // from the album that holds its files deleted its only copy (the
                // record survives for this album, which had nothing). Counted as
                // not imported, not as a duplicate skipped.
                if let record = recordsBySHA[snap.sha256], !snap.isNew, !item.placedInAlbum,
                   !record.albums.contains(where: { $0 === albumRecord }) {
                    progress.filesDeduplicated -= 1
                    progress.filesDropped += 1
                    let reason = if item.nameTakenInAlbum {
                        "it's already archived in another album under that name, and a different photo has the "
                            + "same name here."
                    } else if record.isEncrypted, item.encryptionNonce == nil, item.error == nil,
                              record.encryptionNonce == nil || record.encryptionKeyId == nil {
                        // Its stored bytes can be reproduced only from its recorded key and nonce.
                        "it's archived encrypted by an older version that didn't record which key sealed it, "
                            + "so its copies can't be reproduced here."
                    } else if record.isEncrypted, item.encryptionNonce == nil, item.error == nil {
                        "it's archived encrypted, and its key isn't unlocked. Unlock it in Settings > Encryption, "
                            + "then import it again."
                    } else {
                        "it couldn't be copied or uploaded there (see the errors above), and it's already "
                            + "archived in another album."
                    }
                    progress.errors.append("\(snap.filename) wasn't added to \(settings.albumName): \(reason)")
                } else if let record = recordsBySHA[snap.sha256] {
                    // Membership is additive: importing an image that already
                    // exists into a second album adds the album rather than
                    // moving the record out of the first one.
                    let isNewToAlbum = !record.albums.contains { $0 === albumRecord }
                    if isNewToAlbum {
                        record.albums.append(albumRecord)
                    }

                    if !isNewToAlbum, let fileId = item.b2FileId {
                        b2Updates.append(B2FileIdUpdate(sha256: record.sha256, albumPath: albumKey, fileId: fileId))
                    }
                    // This album's entry records the file at this album's path —
                    // not the record's, which may be another album's.
                    let catalogImage = CatalogImage(
                        filename: record.filename,
                        sha256: record.sha256,
                        sizeBytes: record.sizeBytes,
                        par2Filename: record.par2Filename,
                        b2FileId: item.b2FileId,
                        encryptionAlgorithm: record.isEncrypted ? "AES-256-GCM" : nil,
                        encryptionKeyId: record.encryptionKeyId,
                        encryptionNonce: record.encryptionNonce?.base64EncodedString(),
                        encryptedSizeBytes: encryptedSizes[record.sha256],
                        mediaType: record.mediaType == .video ? MediaType.video.rawValue : nil,
                        durationSeconds: record.durationSeconds
                    )
                    await catalogService.addImage(
                        catalogImage,
                        toAlbum: settings.albumName,
                        year: settings.year,
                        month: settings.month,
                        day: settings.day
                    )

                    // The hash stage counted every duplicate as skipped once. One new
                    // to this album is added instead; one already listed stays counted
                    // once (counting it again here showed twice the duplicates).
                    if isNewToAlbum {
                        catalogItemCount += 1
                        if !snap.isNew { progress.filesDeduplicated -= 1 }
                    }
                    progress.filesCataloged = catalogItemCount
                    progress.currentFilename = snap.filename
                } else {
                    // Record not found in lookup — should not happen
                    progress.filesDropped += 1
                    progress.errors.append("Import failed: \(snap.filename) — could not save to library")
                }
            }

            // Cancelling means "import nothing further", not "discard what is
            // already done". Everything this loop cataloged has had its bytes copied
            // to the volume and uploaded to B2 already, so the same save has to run
            // on both paths — a cancelled import that skipped it left those files on
            // disk with no catalog entry pointing at them, invisible to the app and
            // to a restore, while still reporting success to the caller.
            let wasCancelled = Task.isCancelled
            if wasCancelled {
                if catalogItemCount == 0 && isNewAlbum {
                    modelContext.delete(albumRecord)
                }

                // Orphaned records are swept in `runImportPipeline` once every stage
                // has exited — the hash stage is still inserting while this runs.

                // Only a fully-empty cancellation throws `CancellationError`, so this
                // is the only place a partially-imported run gets to say what happened.
                if catalogItemCount > 0 {
                    progress.errors.append(
                        "Import cancelled — \(catalogItemCount) file(s) already archived were kept"
                    )
                }
            }

            await catalogService.recordB2FileIds(b2Updates)

            do {
                try modelContext.save()
                try await persistCatalog()
            } catch {
                progress.errors.append("Catalog save failed: \(error.localizedDescription)")
            }

            progress.phase = wasCancelled ? .failed : .complete
            progress.activeStages.removeAll()
            return catalogItemCount
        }

        // MARK: - Cancellation teardown
        //
        // This handler must live in `runImportPipeline`'s own async context, not in a
        // `Task {}`. An unstructured task does not inherit cancellation from the task
        // that created it, so a sentinel spawned with `Task {}` only ever observes its
        // *own* cancellation — which the import path never triggers. The import sheet
        // cancels by calling `importTask?.cancel()`, and with the sentinel form nothing
        // downstream saw it: every stage ran to completion and the Cancel button was
        // inert. `withTaskCancellationHandler` here is structured, so it fires when the
        // caller's task is cancelled (and immediately if it already was).
        let catalogItemCount = await withTaskCancellationHandler {
            await catalogSinkTask.value
        } onCancel: {
            // Runs synchronously on the cancelling thread.
            cancelFlag.withLock { $0 = true }

            // Detached stages don't inherit cancellation either, so cancelling each
            // one explicitly is what flips `Task.isCancelled` inside its body. The
            // catalog sink is unstructured too and needs the same treatment, or it
            // keeps draining the backlog after everything upstream has stopped.
            for task in pipelineTasks { task.cancel() }
            catalogSinkTask.cancel()

            // Unblock anyone parked on backpressure or the memory budget, so the
            // stage loops reach their cancellation checks instead of deadlocking.
            Task {
                for ch in allChannels { await ch.cancel() }
                await memoryBudget.cancelAll()
            }
        }

        // Wait for the stages themselves, not just the sink.
        //
        // They are detached, so nothing above waits for them, and returning here
        // hands control straight back to `importFiles`/`importAlbum`, whose `defer`
        // deletes the staging directory. On cancellation a PAR2 or copy stage can
        // still be mid-item — they only check `Task.isCancelled` between iterations
        // — so it would carry on reading and writing files that are being deleted
        // underneath it, producing spurious "Copy failed"/"PAR2 failed" errors and
        // half-written companions. The channels and memory budget are cancelled
        // above, so a stage parked on backpressure is already unblocked and this
        // returns promptly; on the ordinary path the sink only finishes once every
        // upstream channel has, so each of these is already done.
        for task in pipelineTasks { await task.value }

        if Task.isCancelled {
            // Records the hash stage inserted that never reached the catalog sink
            // have no album. Nothing can show them (every view reaches images through
            // an album) and `hydrate` never deletes them, but
            // `SyncCoordinator.isHydrationStale` counts them against the catalog's
            // distinct SHAs forever — so the store looks permanently stale and every
            // launch re-runs a full main-thread hydration, the hang 6dd8ad4 removed.
            //
            // Swept here rather than in the sink: the sink stops first, and the hash
            // stage keeps inserting until it reaches its own cancellation check, so
            // anything cleaned up before this point leaves a second crop behind.
            await MainActor.run {
                let context = ctx.value
                for record in recordsBySHA.records.values where record.albums.isEmpty {
                    context.delete(record)
                }
                try? context.save()
            }
        }

        if Task.isCancelled && catalogItemCount == 0 {
            throw CancellationError()
        }
    }

    /// Apply a precomputed Photos delta to an album: remove catalog images
    /// whose source PHAssets are gone, then import the new PHAssets.
    ///
    /// `mountedVolumes` and `b2Credentials` are required only for removals;
    /// pass empty / nil if the delta has no removals or you don't want to
    /// touch external storage for them.
    func resyncAlbum(
        albumRecord: AlbumRecord,
        delta: AlbumDelta,
        settings: ImportSettings,
        modelContext: ModelContext,
        progress: PhotosImportProgress,
        mountedVolumes: [(volumeID: String, mountURL: URL)] = [],
        b2Credentials: B2Credentials? = nil
    ) async throws {
        // Before the removals: refused part-way, a resync deleted photos and then
        // couldn't add the ones it was asked to.
        if settings.encryptFiles, !delta.added.isEmpty, await !encryptionService.isKeyAvailable {
            throw EncryptionKeyLockedError()
        }
        // Inherit album coordinates so the catalog sink updates the existing
        // AlbumRecord rather than creating a new one.
        var albumSettings = settings
        albumSettings.albumName = albumRecord.name
        albumSettings.year = albumRecord.year
        albumSettings.month = albumRecord.month
        albumSettings.day = albumRecord.day

        // 1. Removals (best-effort — collect errors, continue to additions).
        if !delta.removed.isEmpty {
            // Drive the progress modal's "Removing items" label + bar. The
            // additions pipeline below resets these if it runs.
            await MainActor.run {
                progress.phase = .removing
                progress.totalFiles = delta.removed.count
                progress.currentFile = 0
            }
            let albumPath = "\(albumRecord.year)/\(albumRecord.month)/\(albumRecord.day)/\(albumRecord.name)"
            // A photo whose name a photo staying in the album shares: the file at the
            // path may be that one's (see `AlbumRecord.holdsAnotherPhoto`), so it's
            // left; removing every photo with the name removes it.
            let removing = Set(delta.removed.map(ObjectIdentifier.init))
            let staying = albumRecord.images.filter { !removing.contains(ObjectIdentifier($0)) }
            let stayingNames = Set(staying.map { $0.filename.lowercased() })
            let inputs = delta.removed.filter { !stayingNames.contains($0.filename.lowercased()) }.map { image in
                DeletionService.ImageDeletionInput(
                    sha256: image.sha256,
                    filename: image.filename,
                    par2Filename: image.par2Filename,
                    b2FileId: image.b2FileId,
                    storageLocations: image.storageLocations,
                    albumPath: albumPath
                )
            }

            let delService = DeletionService(b2Service: b2Service)
            let delProgress = DeletionProgress()
            let result = await delService.deleteImageFiles(
                images: inputs,
                mountedVolumes: mountedVolumes,
                b2Credentials: b2Credentials,
                progress: delProgress,
                entireAlbum: false
            )

            for err in result.errors {
                progress.errors.append(err)
            }

            // Catalog + SwiftData cleanup.
            //
            // Only *this* album's catalog entry and files were removed above
            // (`entireAlbum: false`), so an image also filed under another album has
            // to survive here — along with its thumbnail, which is keyed by sha256
            // and shared by every album showing it. Deleting the record outright
            // made the photo vanish from an album whose entry and bytes were
            // untouched, and the next hydration re-created it from those still-present
            // entries with no thumbnail and no storage locations, at which point the
            // integrity pass reported it missing.
            //
            // This is the same cardinality rule the photo-grid, near-duplicate and
            // whole-album delete paths apply via `removeFromAlbum`; this fourth path
            // was missed when membership became many-to-many.
            // Photos also in other albums: an entry of theirs may have recorded a
            // file just deleted (one id per photo, before) — relinked to the file
            // at their own album's path where it's plainly theirs.
            let survivors = delta.removed.filter { $0.isLive && $0.albums.count > 1 }
            if let credentials = b2Credentials {
                let b2 = b2Service
                let updates = await ReconciliationService.relinkUpdates(
                    after: result.deletedB2FileIds,
                    survivors: survivors.map {
                        ReconciliationService.SurvivingPhoto(sha256: $0.sha256, isEncrypted: $0.isEncrypted,
                                                             sizeBytes: $0.sizeBytes)
                    },
                    catalog: await catalogService.currentCatalog(), excludingAlbum: albumPath
                ) { album in
                    guard let files = try? await b2.listAllFiles(bucketId: credentials.bucketId, credentials: credentials,
                                                                 prefix: album + "/") else { return nil }
                    return Dictionary(files.map { (String($0.fileName.dropFirst(album.count + 1)), $0) },
                                      uniquingKeysWith: { first, _ in first })
                }
                await catalogService.recordB2FileIds(updates)
            }

            var deletedSHAs: [String] = []
            for image in delta.removed {
                let sha = image.sha256
                await catalogService.removeImage(
                    sha256: sha,
                    fromAlbum: albumRecord.name,
                    year: albumRecord.year,
                    month: albumRecord.month,
                    day: albumRecord.day
                )
                if image.removeFromAlbum(albumRecord, context: modelContext) {
                    deletedSHAs.append(sha)
                }
                await MainActor.run { progress.currentFile += 1 }
            }
            // Survivors may have kept this album's (now deleted) file id: they take
            // their next album's, by the library's rule.
            let liveSurvivors = survivors.filter(\.isLive)
            if !liveSurvivors.isEmpty {
                let ids = await catalogService.currentCatalog().b2FileIdsByAlbum(for: Set(liveSurvivors.map(\.sha256)))
                for record in liveSurvivors where record.isLive {
                    let id = record.libraryB2FileId(from: ids[record.sha256] ?? [:])
                    if record.b2FileId != id { record.b2FileId = id }
                }
            }
            try? modelContext.save()

            // Only for records that are actually gone — see above.
            for sha in deletedSHAs {
                await thumbnailService.removeThumbnails(for: sha)
            }
        }

        // 2. Additions through the standard pipeline.
        if !delta.added.isEmpty {
            let staging = try makeStagingDirectory()
            defer { try? FileManager.default.removeItem(at: staging) }

            let healthCallback: @Sendable (PipelineHealth) -> Void = { health in
                Task { @MainActor in progress.health = health }
            }
            let assetStream = try await photosService.importAssetsStreaming(
                assets: delta.added,
                to: staging,
                callbacks: PhotosImportCallbacks(health: healthCallback)
            ) { current, total in
                Task { @MainActor in
                    progress.currentFile = current
                    progress.totalFiles = total
                }
            }

            try await runImportPipeline(
                assetStream: assetStream,
                staging: staging,
                photosAlbumId: albumRecord.photosAlbumLocalIdentifier ?? "",
                settings: albumSettings,
                modelContext: modelContext,
                progress: progress
            )
        } else {
            // No additions — make sure the catalog reflects any deletions we made.
            do {
                try await persistCatalog()
            } catch {
                progress.errors.append("Catalog save failed: \(error.localizedDescription)")
            }
            await MainActor.run { progress.phase = .complete }
        }
    }

    // MARK: - Stage implementations (off-main)

    /// Streams from the Photos import into the first pipeline channel.
    private nonisolated func runFeedStage(
        assetStream: AsyncStream<ImportResult>,
        firstChannel: AsyncChannel<PipelineItem>,
        settings: ImportSettings,
        progress: PhotosImportProgress
    ) async {
        defer { firstChannel.finish() }
        await MainActor.run { _ = progress.activeStages.insert(.importing) }
        for await result in assetStream {
            if Task.isCancelled { break }
            switch result {
            case .success(let asset):
                var item = PipelineItem(
                    albumName: settings.albumName,
                    importDate: .now,
                    fileURL: asset.fileURL,
                    originalFilename: asset.originalFilename,
                    phAssetLocalIdentifier: asset.phAssetLocalIdentifier
                )
                item.mediaType = asset.mediaType
                await firstChannel.send(item)
            case .failure(_, let error):
                let msg = "Photos export failed: \(error)"
                await MainActor.run {
                    progress.errors.append(msg)
                    progress.filesDropped += 1
                }
            case .skipped(_, _, let reason):
                await MainActor.run {
                    progress.filesSkipped += 1
                    progress.skipReasons[reason, default: 0] += 1
                }
            }
        }
        await MainActor.run { _ = progress.activeStages.remove(.importing) }
    }

    /// Decodes/re-encodes/resizes images. CPU-heavy work runs off-main.
    ///
    /// Internal (not private) so the cancellation contract every stage shares can
    /// be unit-tested against a real stage body. All eight stages use the same
    /// `for await … if Task.isCancelled { break }` shape; this is the cheapest one
    /// to drive from a test (channels, settings, a staging directory — no Photos,
    /// SwiftData, or network), and `break` vs `continue` is what abe7b51 fixed.
    nonisolated func runConversionStage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        settings: ImportSettings,
        staging: URL,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        await MainActor.run {
            progress.phase = .converting
            progress.activeStages.insert(.converting)
        }

        for await item in inputCh.stream {
            await inputCh.consumed()
            if Task.isCancelled { break }

            // Videos are archived as exported — format/quality/max-dimension
            // settings apply to images only.
            if item.mediaType == .video {
                await outputCh.send(item)
                continue
            }

            var mutableItem = item
            let converted = ImageConversionService.convertImage(
                asset: ImportedAsset(
                    fileURL: item.fileURL,
                    originalFilename: item.originalFilename,
                    creationDate: nil
                ),
                format: settings.imageFormat,
                quality: settings.jpegQuality,
                maxDimension: settings.maxDimension,
                staging: staging
            )
            if converted.fileURL != item.fileURL {
                mutableItem.convertedURL = converted.fileURL
                mutableItem.convertedFilename = converted.originalFilename
            }
            let fname = item.originalFilename
            await MainActor.run {
                progress.filesConverted += 1
                progress.currentFile = progress.filesConverted
                progress.currentFilename = fname
            }
            await outputCh.send(mutableItem)
        }
        await MainActor.run { _ = progress.activeStages.remove(.converting) }
    }

    /// Deterministic collision-safe variant of `filename`, inserting a short hash
    /// of the content before the extension: `IMG_1613.heic` -> `IMG_1613~a1b2c3d4.heic`.
    /// Stable across imports because it's derived from the (unique) sha256, so a
    /// re-import that dedups by sha reuses the same disambiguated name.
    nonisolated static func disambiguatedFilename(_ filename: String, sha256: String) -> String {
        let suffix = "~" + sha256.prefix(8)
        let ns = filename as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        return ext.isEmpty ? "\(base)\(suffix)" : "\(base)\(suffix).\(ext)"
    }

    /// Resolve the stored filename for a brand-new record and record its ownership.
    /// If the album already has a *different* asset (different sha256) under this
    /// filename (case-insensitively), returns the disambiguated variant so the two
    /// never share a storage path; otherwise returns `filename` unchanged.
    @MainActor
    private static func collisionFreeFilename(
        _ filename: String,
        sha256: String,
        registry: FilenameRegistry,
        settings: ImportSettings,
        ctx: ModelContext
    ) -> String {
        seedRegistryIfNeeded(registry, settings: settings, ctx: ctx)
        let key = filename.lowercased()
        if let owner = registry.owners[key], owner != sha256 {
            let resolved = disambiguatedFilename(filename, sha256: sha256)
            registry.owners[resolved.lowercased()] = sha256
            return resolved
        }
        registry.owners[key] = sha256
        return filename
    }

    /// An unencrypted import into an album that holds encrypted photos, with
    /// nobody asked how to store the new ones: a sync brought them, or turned the
    /// default off, after the question would have been asked.
    struct AlbumNowEncryptedError: LocalizedError {
        var errorDescription: String? {
            "This album holds encrypted photos, and this import isn't encrypted. "
                + "Try again to choose how to store the new ones."
        }
    }

    /// An import that must encrypt (with encryption on by default, or into an
    /// encrypted album when asked) while the key is locked: refused, never stored
    /// unencrypted in its place.
    struct EncryptionKeyLockedError: LocalizedError {
        var errorDescription: String? {
            "These photos are to be encrypted, but the encryption key is locked. "
                + "Unlock it in Settings > Encryption, then try again."
        }
    }

    nonisolated static func b2FileIds(inAlbum settings: ImportSettings, of catalog: Catalog) -> [String: String] {
        let images = catalog.years[settings.year]?.months[settings.month]?.days[settings.day]?
            .albums[settings.albumName]?.images ?? []
        var ids: [String: String] = [:]
        for image in images { if let id = image.b2FileId { ids[image.sha256] = id } }
        return ids
    }

    /// Claim `filename` in the target album for a photo that already has it (a
    /// duplicate keeps its record's name). False when a different photo holds it.
    @MainActor
    private static func claimFilename(
        _ filename: String,
        sha256: String,
        registry: FilenameRegistry,
        settings: ImportSettings,
        ctx: ModelContext
    ) -> Bool {
        seedRegistryIfNeeded(registry, settings: settings, ctx: ctx)
        let key = filename.lowercased()
        if registry.contested.contains(key) { return false }
        if let owner = registry.owners[key], owner != sha256 { return false }
        registry.owners[key] = sha256
        return true
    }

    /// The record keeps one B2 id, its primary album's (`libraryB2FileId`): this
    /// album's file when it has none yet or this is that album. Another album's
    /// upload taking it over left the record on that album's file, which deleting
    /// that album killed for every album the photo is in.
    @MainActor
    private static func keepB2FileId(_ fileId: String, of record: ImageRecord?, albumKey: String) {
        guard let record else { return }
        if record.b2FileId == nil || record.primaryAlbumKey == nil || record.primaryAlbumKey == albumKey {
            record.b2FileId = fileId
        }
    }

    /// Seed the registry from the target album's existing records (pre-import
    /// state) so a re-import collides a new asset against names already on disk,
    /// not just names added earlier in this same run.
    @MainActor
    private static func seedRegistryIfNeeded(
        _ registry: FilenameRegistry,
        settings: ImportSettings,
        ctx: ModelContext
    ) {
        guard !registry.seeded else { return }
        registry.seeded = true
        let albumName = settings.albumName
        let albumYear = settings.year
        let albumMonth = settings.month
        let albumDay = settings.day
        guard let album = AlbumRecord.existing(name: albumName, year: albumYear, month: albumMonth,
                                               day: albumDay, in: ctx) else { return }
        for image in album.images {
            let key = image.filename.lowercased()
            if let owner = registry.owners[key] {
                if owner != image.sha256 { registry.contested.insert(key) }
            } else {
                registry.owners[key] = image.sha256
            }
        }
    }

    /// Hash + dedup. SHA-256 runs on the hasher actor; perceptual hash and
    /// near-dup scan run off-main. SwiftData fetch+insert is batched into one
    /// MainActor.run per item to preserve fetch-then-insert atomicity.
    private nonisolated func runHashStage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        settings: ImportSettings,
        ctx: UnsafeSendable<ModelContext>,
        recordsBySHA: RecordLookup,
        filenameRegistry: FilenameRegistry,
        candidatesLock: OSAllocatedUnfairLock<[(sha256: String, filename: String, hash: Data)]>,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        await MainActor.run {
            progress.phase = .hashing
            progress.currentFile = 0
            progress.activeStages.insert(.hashing)
        }

        for await item in inputCh.stream {
            await inputCh.consumed()
            if Task.isCancelled { break }

            var mutableItem = item
            let fileToHash = item.convertedURL ?? item.fileURL
            do {
                let (hash, size) = try await self.hasher.sha256AndSize(of: fileToHash)
                mutableItem.sha256 = hash
                mutableItem.sizeBytes = size

                let phAssetId = item.phAssetLocalIdentifier
                // Atomic dedup decision on main: check batch first, then DB.
                let existing: (filename: String, sizeBytes: Int64)? = try await MainActor.run {
                    let modelContext = ctx.value
                    if let batchRecord = recordsBySHA[hash] {
                        // Track every backing asset id — byte-identical Photos
                        // duplicates map many assets to one record, and album
                        // diffs would re-add untracked ids forever.
                        if let id = phAssetId {
                            batchRecord.trackPHAsset(id)
                        }
                        return (batchRecord.filename, batchRecord.sizeBytes)
                    }
                    let descriptor = FetchDescriptor<ImageRecord>(
                        predicate: #Predicate { $0.sha256 == hash }
                    )
                    let dbResults = try modelContext.fetch(descriptor)
                    if let dbRecord = dbResults.first {
                        if let id = phAssetId {
                            dbRecord.trackPHAsset(id)
                        }
                        recordsBySHA[hash] = dbRecord
                        return (dbRecord.filename, dbRecord.sizeBytes)
                    }
                    return nil
                }

                if let existing {
                    mutableItem.isDuplicate = true
                    // Its name, in the target album: claimed, so a different photo
                    // arriving later is renamed as usual — or, held by a different
                    // photo already, not taken over (it can't be renamed: the record
                    // keeps one name in every album). Unclaimed, the two shared one
                    // path on the volumes and in B2, each overwriting the other.
                    let existingName = existing.filename
                    let nameFree = await MainActor.run {
                        Self.claimFilename(existingName, sha256: hash, registry: filenameRegistry,
                                           settings: settings, ctx: ctx.value)
                    }
                    if !nameFree { mutableItem.nameTakenInAlbum = true }
                    mutableItem.snapshot = ImageRecordSnapshot(
                        sha256: hash,
                        filename: existing.filename,
                        sizeBytes: existing.sizeBytes,
                        isNew: false
                    )
                    await MainActor.run { progress.filesDeduplicated += 1 }
                } else {
                    // Brand-new record. Heavy work off-main:
                    //   1. thumbnail (already on thumbnail actor)
                    //   2. perceptual hash (CPU) — images only; dHash is an image algorithm
                    //   3. near-dup scan (CPU + thread-safe lock)
                    var pHash: Data?
                    if item.mediaType == .video {
                        if let probe = try? await self.thumbnailService.generateVideoThumbnail(
                            for: fileToHash, sha256: hash
                        ) {
                            mutableItem.durationSeconds = probe.durationSeconds
                            mutableItem.pixelWidth = probe.pixelWidth
                            mutableItem.pixelHeight = probe.pixelHeight
                        }
                    } else {
                        try? await self.thumbnailService.generateThumbnail(for: fileToHash, sha256: hash)
                        pHash = try? PerceptualHash.compute(for: fileToHash)
                    }
                    if let pHash {
                        mutableItem.perceptualHash = pHash
                    }

                    var nearDupMatch: NearDuplicateMatch?
                    if settings.detectNearDuplicates, let pHash {
                        let originalFilename = item.originalFilename
                        let candidates = candidatesLock.withLock { $0 }
                        for candidate in candidates {
                            let distance = PerceptualHash.hammingDistance(pHash, candidate.hash)
                            if distance < settings.nearDuplicateThreshold {
                                nearDupMatch = NearDuplicateMatch(
                                    newFilename: originalFilename,
                                    newSha256: hash,
                                    existingFilename: candidate.filename,
                                    existingSha256: candidate.sha256,
                                    hammingDistance: distance
                                )
                                break
                            }
                        }
                        candidatesLock.withLock {
                            $0.append((hash, originalFilename, pHash))
                        }
                    }

                    let activeFilename = item.activeFilename
                    let pHashCopy = pHash
                    let matchToAppend = nearDupMatch
                    let mediaType = item.mediaType
                    let duration = mutableItem.durationSeconds
                    let pixelWidth = mutableItem.pixelWidth
                    let pixelHeight = mutableItem.pixelHeight
                    // Resolve a collision-free stored name (disambiguated if a
                    // different asset already owns this filename in the album) and
                    // use it for both the record and the snapshot so every
                    // downstream stage keys off one consistent name.
                    let storedFilename = await MainActor.run { () -> String in
                        let modelContext = ctx.value
                        let resolvedName = Self.collisionFreeFilename(
                            activeFilename, sha256: hash,
                            registry: filenameRegistry, settings: settings, ctx: modelContext
                        )
                        let record = ImageRecord(
                            sha256: hash,
                            filename: resolvedName,
                            sizeBytes: size,
                            phAssetLocalIdentifier: phAssetId,
                            mediaType: mediaType,
                            durationSeconds: duration,
                            pixelWidth: pixelWidth,
                            pixelHeight: pixelHeight
                        )
                        record.thumbnailState = .generated
                        if let pHashCopy {
                            record.perceptualHash = pHashCopy
                        }
                        if let matchToAppend {
                            progress.nearDuplicates.append(matchToAppend)
                            progress.nearDuplicatesFound += 1
                        }
                        modelContext.insert(record)
                        recordsBySHA[hash] = record
                        return resolvedName
                    }
                    mutableItem.snapshot = ImageRecordSnapshot(
                        sha256: hash,
                        filename: storedFilename,
                        sizeBytes: size,
                        isNew: true
                    )
                }
            } catch {
                let errMsg = "Hash failed: \(item.originalFilename) — \(error.localizedDescription)"
                mutableItem.error = errMsg
                await MainActor.run { progress.errors.append(errMsg) }
            }

            let fname = item.originalFilename
            await MainActor.run {
                progress.filesHashed += 1
                progress.currentFile = progress.filesHashed
                progress.currentFilename = fname
            }
            await outputCh.send(mutableItem)
        }
        await MainActor.run { _ = progress.activeStages.remove(.hashing) }
    }

    /// Encrypts new files when `encryptsNewPhotos`, and reproduces encrypted
    /// duplicates' stored bytes either way. Synchronous AES-GCM runs off-main.
    private nonisolated func runEncryptionStage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        staging: URL,
        encryptsNewPhotos: Bool,
        encKey: SymmetricKey?,
        encKeyId: String?,
        encKeys: [String: SymmetricKey],
        recordsBySHA: RecordLookup,
        memoryBudget: MemoryBudgetSemaphore,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        // Shown only when this import encrypts its new photos: re-sealing a few
        // duplicates for an unencrypted album isn't "encrypting files".
        if encryptsNewPhotos {
            await MainActor.run {
                progress.phase = .encrypting
                progress.currentFile = 0
                progress.activeStages.insert(.encrypting)
            }
        }

        for await item in inputCh.stream {
            await inputCh.consumed()
            if Task.isCancelled { break }

            var mutableItem = item
            guard let snap = item.snapshot, item.error == nil, !item.nameTakenInAlbum else {
                await outputCh.send(mutableItem)
                continue
            }
            // An archived photo coming through again (into another album, say) is
            // encrypted only if its record is, under its own key and nonce: that
            // reproduces its stored bytes exactly, so this album's copies match the
            // record. Skipped here, its plaintext reached the volumes — under a
            // record that says encrypted — and B2 Sync could upload it from there.
            // With a key that isn't unlocked (or none recorded) its bytes can't be
            // reproduced; the copy and upload stages then leave it out.
            if snap.isNew, !encryptsNewPhotos {
                await outputCh.send(mutableItem)
                continue
            }
            var recordedNonce: Data?
            var sealingKey = encKey
            if !snap.isNew {
                let sha = snap.sha256
                let recorded = await MainActor.run {
                    recordsBySHA[sha].map { ($0.isEncrypted, $0.encryptionNonce, $0.encryptionKeyId) }
                }
                // A record with no key id predates them: which key sealed it isn't
                // known, and re-sealing it under the wrong one would put copies here
                // that don't match the archived bytes. It's left out.
                guard let (isEncrypted, nonce, keyId) = recorded, isEncrypted, let nonce,
                      let keyId, let key = encKeys[keyId] else {
                    await outputCh.send(mutableItem)
                    continue
                }
                recordedNonce = nonce
                sealingKey = key
            }
            guard let sealingKey else {
                await outputCh.send(mutableItem)
                continue
            }

            // CryptoKit AES-GCM is one-shot in-memory (~2x file size held at once).
            // Store oversized files unencrypted with a surfaced warning instead of
            // risking memory exhaustion mid-import. Not an `item.error`: the file
            // still flows through PAR2/copy/upload as plaintext.
            if snap.sizeBytes > Constants.Media.encryptionSizeLimit {
                let filename = snap.filename
                await MainActor.run {
                    progress.errors.append(
                        "\(filename) was stored unencrypted: it exceeds the "
                        + "\(Constants.Media.encryptionSizeLimit / (1024 * 1024 * 1024)) GB encryption limit."
                    )
                }
                await outputCh.send(mutableItem)
                continue
            }

            // In a folder named by content: a duplicate keeps its record's name, which
            // a different photo in this import may share — side by side, one
            // overwrote the other's ciphertext before it was copied and uploaded.
            let encryptedDir = staging.appendingPathComponent(snap.sha256, isDirectory: true)
            let encryptedURL = encryptedDir.appendingPathComponent(snap.filename + ".enc")
            // Reserve budget for the one-shot seal's peak (~3x file size) so a
            // batch of large videos can't stack their buffers all at once.
            let encWeight = snap.sizeBytes * Constants.Media.encryptionMemoryFactor
            await memoryBudget.acquire(encWeight)
            do {
                try FileManager.default.createDirectory(at: encryptedDir, withIntermediateDirectories: true)
                let (nonce, encSize) = try EncryptionService.encryptFileWithKey(
                    at: item.activeFileURL, to: encryptedURL, sha256: snap.sha256, key: sealingKey,
                    nonce: recordedNonce
                )
                mutableItem.encryptedURL = encryptedURL
                mutableItem.encryptionNonce = nonce
                mutableItem.encryptedSize = encSize

                let sha = snap.sha256
                let fname = snap.filename
                let isNew = snap.isNew
                await MainActor.run {
                    if isNew, let record = recordsBySHA[sha] {
                        record.isEncrypted = true
                        record.encryptionNonce = nonce
                        record.encryptionKeyId = encKeyId
                    }
                    // Counted and shown for new photos only: a duplicate re-sealed for
                    // an unencrypted album isn't "encrypting files", and its count is 0.
                    if isNew {
                        progress.filesEncrypted += 1
                        progress.currentFile = progress.filesEncrypted
                        progress.currentFilename = fname
                    }
                }
            } catch {
                let errMsg = "Encrypt failed: \(snap.filename) — \(error.localizedDescription)"
                mutableItem.error = errMsg
                await MainActor.run { progress.errors.append(errMsg) }
            }
            await memoryBudget.release(encWeight)

            await outputCh.send(mutableItem)
        }
        await MainActor.run { _ = progress.activeStages.remove(.encrypting) }
    }

    /// Generates PAR2 recovery data. File I/O, Reed-Solomon math, and Metal
    /// dispatch all run off-main; the per-file `onProgress` callback hops
    /// back to MainActor explicitly.
    private nonisolated func runPAR2Stage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        staging: URL,
        cancelFlag: OSAllocatedUnfairLock<Bool>,
        recordsBySHA: RecordLookup,
        memoryBudget: MemoryBudgetSemaphore,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        await MainActor.run {
            progress.phase = .par2
            progress.currentFile = 0
            progress.activeStages.insert(.par2)
        }

        for await item in inputCh.stream {
            await inputCh.consumed()
            if Task.isCancelled { break }

            var mutableItem = item
            guard let snap = item.snapshot, item.error == nil, snap.isNew else {
                await outputCh.send(mutableItem)
                continue
            }

            let snapFilename = snap.filename
            await MainActor.run {
                progress.currentFilename = snapFilename
                progress.par2FileFraction = 0
            }

            // Reserve budget for the whole-file load plus the Metal buffer
            // (~2x file size in unified memory) before the GPU dispatch.
            let par2Weight = snap.sizeBytes * Constants.Media.par2MemoryFactor
            await memoryBudget.acquire(par2Weight)
            do {
                let par2URL = try self.redundancyService.generatePAR2(
                    for: item.activeFileURL,
                    outputDirectory: staging,
                    logicalName: snap.filename,
                    onProgress: { fraction in
                        Task { @MainActor in
                            progress.par2FileFraction = fraction
                        }
                    },
                    cancelFlag: cancelFlag
                )
                mutableItem.par2Filename = par2URL.lastPathComponent
                mutableItem.par2URL = par2URL
                mutableItem.par2CompanionURLs = Self.par2CompanionURLs(
                    index: par2URL, protecting: item.activeFileURL, logicalName: snap.filename, staging: staging
                )

                let sha = snap.sha256
                let par2Name = par2URL.lastPathComponent
                await MainActor.run {
                    if let record = recordsBySHA[sha] {
                        record.par2Filename = par2Name
                    }
                    progress.filesProtected += 1
                    progress.currentFile += 1
                }
            } catch {
                let errMsg = "PAR2 failed: \(snap.filename) — \(error.localizedDescription)"
                mutableItem.error = errMsg
                await MainActor.run {
                    progress.errors.append(errMsg)
                    progress.currentFile += 1
                }
            }
            await memoryBudget.release(par2Weight)

            await outputCh.send(mutableItem)
        }
        await MainActor.run { _ = progress.activeStages.remove(.par2) }
    }

    /// The PAR2 set just written for an item, without listing staging: the names
    /// are a pure function of the protected file's size and logical name. Falls
    /// back to the directory listing if a predicted file is missing, so a naming
    /// drift can only cost the old listing, never a companion.
    nonisolated static func par2CompanionURLs(
        index: URL, protecting fileURL: URL, logicalName: String, staging: URL
    ) -> [URL] {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue {
            let names = RedundancyService.par2SetFilenames(logicalName: logicalName, dataSize: size)
            let urls = [staging.appendingPathComponent(names.index), staging.appendingPathComponent(names.volume)]
            if names.index == index.lastPathComponent, urls.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                return urls
            }
        }
        return RedundancyService.companionFiles(forIndex: index.lastPathComponent, in: staging)
    }

    /// Companion files to mirror/upload for an item: the carried set when PAR2
    /// recorded one, else the staging listing (the pre-existing behaviour).
    nonisolated static func companions(of item: PipelineItem, staging: URL) -> [URL] {
        item.par2CompanionURLs.isEmpty
            ? RedundancyService.companionFiles(forIndex: item.par2Filename, in: staging)
            : item.par2CompanionURLs
    }

    /// Ensure `dest` is a faithful copy of `source`, replacing any pre-existing
    /// file whose size doesn't match (stale, partial, or zero-byte leftover).
    /// Storage paths are now disambiguated per asset (see `collisionFreeFilename`),
    /// so `dest` belongs to exactly one record — a size mismatch means a damaged
    /// copy of *this* file to replace, never a different asset to clobber. Throws
    /// if the copy ultimately fails so the caller records a real per-volume error
    /// instead of a phantom success.
    ///
    /// Internal (not private) so the copy stage's idempotency can be unit-tested —
    /// it is what makes a re-run of an interrupted import cheap instead of
    /// duplicating work, and what stops a truncated file from being kept.
    nonisolated static func ensureFileMirrored(from source: URL, to dest: URL) throws {
        let fm = FileManager.default
        let sourceSize = (try fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value
        if fm.fileExists(atPath: dest.path) {
            let destSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value
            if let sourceSize, let destSize, destSize == sourceSize, destSize > 0 {
                return // existing file matches the source — trust it
            }
            try fm.removeItem(at: dest) // mismatched/partial/empty — replace it
        }
        try fm.copyItem(at: source, to: dest)
    }

    /// Copies files (and PAR2 companions) to external volumes. Per-file I/O
    /// runs off-main. Volume cleanup (lastSyncedAt + stop access) runs after
    /// the loop and is MainActor.run-non-cancellable so it always completes.
    private nonisolated func runCopyStage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        staging: URL,
        settings: ImportSettings,
        resolvedVolumes: [ResolvedVolume],
        volumeRecords: UnsafeSendable<[(volumeID: String, record: VolumeRecord)]>,
        recordsBySHA: RecordLookup,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        await MainActor.run {
            progress.phase = .copying
            progress.currentFile = 0
            progress.activeStages.insert(.copying)
        }

        for await item in inputCh.stream {
            await inputCh.consumed()
            if Task.isCancelled { break }

            var mutableItem = item
            guard let snap = item.snapshot, item.error == nil else {
                await outputCh.send(mutableItem)
                continue
            }

            // A duplicate whose name another photo holds in this album: that path
            // is the other photo's.
            if item.nameTakenInAlbum {
                await outputCh.send(mutableItem)
                continue
            }
            // An archived encrypted photo whose bytes this import could not
            // reproduce (encryption off, or another key): its plaintext is not
            // mirrored under a record that says encrypted. Its existing copies stay
            // where they are; the catalog stage leaves it out of the album.
            let sha = snap.sha256
            let recordIsEncrypted = await MainActor.run { recordsBySHA[sha]?.isEncrypted ?? false }
            if recordIsEncrypted && item.encryptionNonce == nil {
                let message = "\(snap.filename) is archived encrypted, and this import can't encrypt it with "
                    + "the same key, so it wasn't copied into this album's folder. Its other copies are unchanged."
                await MainActor.run { progress.errors.append(message) }
                await outputCh.send(mutableItem)
                continue
            }

            let sourceFile = item.activeFileURL
            var newLocations: [StorageLocation] = []
            var copyErrors: [String] = []

            for vol in resolvedVolumes {
                let destBase = vol.url
                    .appendingPathComponent(settings.year, isDirectory: true)
                    .appendingPathComponent(settings.month, isDirectory: true)
                    .appendingPathComponent(settings.day, isDirectory: true)
                    .appendingPathComponent(settings.albumName, isDirectory: true)

                do {
                    try FileManager.default.createDirectory(at: destBase, withIntermediateDirectories: true)

                    // Mirror the image. Do NOT blindly trust a pre-existing file at the
                    // destination: a stale/partial/wrong leftover (e.g. from a failed delete
                    // or an interrupted run) would otherwise be silently kept while the
                    // location is recorded as valid — the file then reads as "missing" on
                    // verification even though B2 got a fresh copy. `ensureFileMirrored`
                    // replaces any dest whose size doesn't match the source.
                    let dest = destBase.appendingPathComponent(snap.filename)
                    try Self.ensureFileMirrored(from: sourceFile, to: dest)

                    let relativePath = "\(settings.year)/\(settings.month)/\(settings.day)/\(settings.albumName)/\(snap.filename)"
                    let location = StorageLocation(volumeID: vol.volumeID, relativePath: relativePath)
                    if !mutableItem.storageLocations.contains(location) {
                        mutableItem.storageLocations.append(location)
                    }
                    newLocations.append(location)

                    // Copy PAR2 companion files (index + vol)
                    if !item.par2Filename.isEmpty {
                        for companion in Self.companions(of: item, staging: staging) {
                            let cdest = destBase.appendingPathComponent(companion.lastPathComponent)
                            try Self.ensureFileMirrored(from: companion, to: cdest)
                        }
                    }
                } catch {
                    copyErrors.append("Copy failed: \(snap.filename) to \(vol.label) — \(error.localizedDescription)")
                }
            }

            // Record copy failures WITHOUT blocking the independent B2 upload stage.
            // External-volume mirroring and B2 upload are separate redundancy targets;
            // a flaky/disconnected drive must not stop the file reaching B2 (and vice
            // versa). Surfaced via `copyError` + progress.errors, never `item.error`.
            if !copyErrors.isEmpty {
                mutableItem.copyError = copyErrors.joined(separator: "; ")
            }
            if !newLocations.isEmpty { mutableItem.placedInAlbum = true }

            let locsToAppend = newLocations
            let errsToAppend = copyErrors
            await MainActor.run {
                if let record = recordsBySHA[sha] {
                    for location in locsToAppend {
                        if !record.storageLocations.contains(location) {
                            record.storageLocations.append(location)
                        }
                    }
                }
                for err in errsToAppend {
                    progress.errors.append(err)
                }
                progress.filesCopied += 1
            }

            await outputCh.send(mutableItem)
        }

        // Cleanup runs whether the loop ended naturally or via cancellation.
        await MainActor.run {
            for (_, volRecord) in volumeRecords.value {
                volRecord.lastSyncedAt = .now
            }
            _ = progress.activeStages.remove(.copying)
        }
        // The library URL was never security-scope-accessed, so skip it here.
        for vol in resolvedVolumes where vol.volumeID != Constants.Storage.libraryVolumeID {
            vol.url.stopAccessingSecurityScopedResource()
        }
    }

    /// Uploads to B2. Network I/O is already async; only progress + record
    /// mutations need MainActor hops.
    ///
    /// Up to `Constants.Media.b2UploadConcurrency` items upload at once, and one
    /// listing of the album's B2 folder replaces the per-file existence checks —
    /// previously every photo cost ~6 sequential round-trips (exists, upload URL,
    /// upload, then exists + upload for each PAR2 companion). What lands in the
    /// bucket, and under which names, is unchanged.
    private nonisolated func runUploadStage(
        inputCh: AsyncChannel<PipelineItem>,
        outputCh: AsyncChannel<PipelineItem>,
        staging: URL,
        settings: ImportSettings,
        credentials: B2Credentials,
        recordsBySHA: RecordLookup,
        albumB2Ids: [String: String],
        memoryBudget: MemoryBudgetSemaphore,
        progress: PhotosImportProgress
    ) async {
        defer { outputCh.finish() }
        await MainActor.run {
            progress.phase = .uploading
            progress.currentFile = 0
            progress.activeStages.insert(.uploading)
        }

        let remoteBase = "\(settings.year)/\(settings.month)/\(settings.day)/\(settings.albumName)"
        // A failed listing is not an error: the index then answers "unknown" and
        // each file falls back to its own (retried) lookup.
        let listing = try? await b2Service.listAllFiles(
            bucketId: credentials.bucketId, credentials: credentials, prefix: remoteBase + "/"
        )
        let index = RemoteAlbumIndex(listing: listing)
        // This stage's own count of items, uploaded or not: the shared counter is
        // also set by stages running alongside it, and uploads run concurrently.
        let processedCount = OSAllocatedUnfairLock(initialState: 0)

        // Items go on in the order they came in, though uploads finish in any order:
        // the catalog stage counts a photo new to the album by the first of its
        // copies to arrive, and a duplicate overtaking its new photo (adopting the
        // file while the photo still uploaded its PAR2 companions) was counted as
        // the new one — or dropped as "archived in another album" if it failed.
        var nextSequence = 0
        var nextToSend = 0
        var finished: [Int: PipelineItem] = [:]
        func send(_ item: PipelineItem, sequence: Int) async {
            finished[sequence] = item
            while let ready = finished.removeValue(forKey: nextToSend) {
                await outputCh.send(ready)
                nextToSend += 1
            }
        }

        await withTaskGroup(of: (Int, PipelineItem).self) { group in
            var inFlight = 0
            for await item in inputCh.stream {
                await inputCh.consumed()
                if Task.isCancelled { break }
                let sequence = nextSequence
                nextSequence += 1

                // A duplicate whose album slot another photo holds: that photo's file.
                guard item.snapshot != nil, item.error == nil, !item.nameTakenInAlbum else {
                    await send(item, sequence: sequence)
                    continue
                }

                if inFlight >= Constants.Media.b2UploadConcurrency, let (doneSequence, done) = await group.next() {
                    inFlight -= 1
                    await send(done, sequence: doneSequence)
                }
                group.addTask {
                    let uploaded = await self.uploadItem(
                        item, remoteBase: remoteBase, staging: staging, credentials: credentials,
                        index: index, recordsBySHA: recordsBySHA, albumB2Ids: albumB2Ids,
                        memoryBudget: memoryBudget, processedCount: processedCount, progress: progress
                    )
                    return (sequence, uploaded)
                }
                inFlight += 1
            }
            for await (doneSequence, done) in group {
                await send(done, sequence: doneSequence)
            }
        }
        await MainActor.run { _ = progress.activeStages.remove(.uploading) }
    }

    /// Upload one item (or adopt the file already at its path) and its PAR2
    /// companions. Never throws: failures are recorded on the item and in
    /// `progress.errors`, as the sequential stage did.
    private nonisolated func uploadItem(
        _ item: PipelineItem,
        remoteBase: String,
        staging: URL,
        credentials: B2Credentials,
        index: RemoteAlbumIndex,
        recordsBySHA: RecordLookup,
        albumB2Ids: [String: String],
        memoryBudget: MemoryBudgetSemaphore,
        processedCount: OSAllocatedUnfairLock<Int>,
        progress: PhotosImportProgress
    ) async -> PipelineItem {
        var mutableItem = item
        guard let snap = item.snapshot else { return item }
        let remotePath = "\(remoteBase)/\(snap.filename)"
        // Counted when done: taken at the start, an earlier item finishing after a
        // later one moved the shared counter backwards.
        func done() -> Int { processedCount.withLock { $0 += 1; return $0 } }

        // A large file uploads in parallel parts, each a `b2PartSize` buffer —
        // reserve them against the same budget encryption and PAR2 use.
        let uploadSize = max(snap.sizeBytes, item.encryptedSize ?? 0)
        let budgetWeight = uploadSize > Constants.Media.b2LargeFileThreshold
            ? Constants.Media.b2PartSize * Int64(B2Service.largeFilePartConcurrency)
            : 0
        await memoryBudget.acquire(budgetWeight)

        // Holds the path until settled: byte-identical photos in one import share
        // a stored name, and two concurrent uploads of it would both see "absent".
        let known = await index.claim(remotePath)
        var settledAs: B2FileListing?
        var pathFinished = false   // released exactly once, before the companions
        do {
            // What is at the path: the album listing's answer, or one lookup.
            let atPath: B2FileListing? = switch known {
            case .listed(let listing): listing
            case .unknown: try await self.b2Service.fileAtPath(
                fileName: remotePath, bucketId: credentials.bucketId, credentials: credentials
            )
            }
            settledAs = atPath

            // Adopt what is already at the path only when it is plainly this
            // file: unencrypted, and the size of the bytes about to be uploaded.
            // An encrypted one there may be another import's bytes under another
            // nonce, and an unencrypted photo must not take another Mac's
            // ciphertext (16 bytes longer) as its own. Otherwise upload.
            // An archived encrypted photo coming through again is re-encrypted
            // under its own nonce when this import has its key; without that,
            // only its plaintext is here, and nothing of it is uploaded or
            // adopted (nor copied, by the copy stage).
            let sha = snap.sha256
            let (recordIsEncrypted, recordedId) = await MainActor.run {
                (recordsBySHA[sha]?.isEncrypted ?? false, recordsBySHA[sha]?.b2FileId)
            }
            let hasFreshCiphertext = item.encryptionNonce != nil
            let mayUpload = !recordIsEncrypted || hasFreshCiphertext
            var adoptable: B2FileListing?
            if let atPath, !recordIsEncrypted, !hasFreshCiphertext {
                let size = (try? FileManager.default.attributesOfItem(atPath: item.activeFileURL.path)[.size] as? NSNumber)?.int64Value
                adoptable = atPath.contentLength == size ? atPath : nil
            } else if let atPath, recordIsEncrypted, !snap.isNew,
                      atPath.fileId == recordedId || atPath.fileId == albumB2Ids[sha] {
                // Re-encrypted under its recorded nonce, it is the archived file
                // byte for byte — and that file is at the path under an id the
                // catalog records for it (this album's entry's, or the record's):
                // nothing to upload. (Re-importing an encrypted album used to
                // upload every photo again.)
                adoptable = atPath
            }
            let albumKey = remoteBase
            if adoptable == nil, mayUpload {
                let uploadOnAttempt: @Sendable (Int) -> Void = { attempt in
                    Task { @MainActor in
                        if attempt == 0 {
                            progress.health = .normal
                        } else {
                            progress.health = .slow(.b2Retrying(attempt: attempt))
                        }
                    }
                }
                let fileId = try await self.b2Service.uploadImage(
                    fileURL: item.activeFileURL,
                    remotePath: remotePath,
                    sha256: snap.sha256,
                    credentials: credentials,
                    onAttempt: uploadOnAttempt
                )
                let uploadedSize = (try? FileManager.default.attributesOfItem(atPath: item.activeFileURL.path)[.size] as? NSNumber)?.int64Value
                settledAs = B2FileListing(fileId: fileId, fileName: remotePath, contentLength: uploadedSize ?? -1)
                mutableItem.b2FileId = fileId
                mutableItem.placedInAlbum = true
                await MainActor.run { Self.keepB2FileId(fileId, of: recordsBySHA[sha], albumKey: albumKey) }
            } else if let adopted = adoptable {
                // This album's entry records the file at its path, so the catalog
                // stage has it whether or not the record does.
                mutableItem.b2FileId = adopted.fileId
                mutableItem.placedInAlbum = true
                await MainActor.run { Self.keepB2FileId(adopted.fileId, of: recordsBySHA[sha], albumKey: albumKey) }
            }
            await index.finish(remotePath, now: settledAs)
            pathFinished = true

            // Upload PAR2 companion files (index + vol)
            if !item.par2Filename.isEmpty {
                for companion in Self.companions(of: item, staging: staging) {
                    try await ensureCompanion(
                        "\(remoteBase)/\(companion.lastPathComponent)", from: companion,
                        index: index, credentials: credentials
                    )
                }
            }

            let fname = snap.filename
            // Nothing uploaded or adopted (an archived encrypted photo): not counted.
            let counted = adoptable != nil || mayUpload
            let processed = done()
            await MainActor.run {
                if counted { progress.filesUploaded += 1 }
                progress.currentFile = processed
                progress.currentFilename = fname
            }
        } catch {
            if !pathFinished { await index.finish(remotePath, now: settledAs) }
            let errMsg = error.localizedDescription
            mutableItem.error = errMsg
            let processed = done()
            await MainActor.run {
                progress.errors.append(errMsg)
                progress.currentFile = processed
            }
        }
        await memoryBudget.release(budgetWeight)
        return mutableItem
    }

    /// Make sure a PAR2 companion is in the bucket, uploading it if not. A
    /// companion's name is derived from the photo's, so one there is its own.
    private nonisolated func ensureCompanion(
        _ remotePath: String,
        from fileURL: URL,
        index: RemoteAlbumIndex,
        credentials: B2Credentials
    ) async throws {
        let known = await index.claim(remotePath)
        var settledAs: B2FileListing?
        do {
            settledAs = switch known {
            case .listed(let listing): listing
            case .unknown: try await b2Service.fileAtPath(
                fileName: remotePath, bucketId: credentials.bucketId, credentials: credentials
            )
            }
            if settledAs == nil {
                let fileId = try await b2Service.uploadImage(
                    fileURL: fileURL, remotePath: remotePath, sha256: "", credentials: credentials
                )
                settledAs = B2FileListing(fileId: fileId, fileName: remotePath, contentLength: -1)
            }
            await index.finish(remotePath, now: settledAs)
        } catch {
            await index.finish(remotePath, now: settledAs)
            throw error
        }
    }

}

/// What an album's B2 folder holds, for one import's upload stage.
///
/// Seeded from a single listing so files' presence and size are known without a
/// request each. It also serializes decisions about the *same* remote path:
/// byte-identical photos in one import resolve to one stored name, and with
/// uploads running concurrently both copies could otherwise see "absent" and
/// upload it twice.
private actor RemoteAlbumIndex {
    enum Known {
        /// Per the listing (or this import): the file at the path, nil if none.
        case listed(B2FileListing?)
        /// No listing to consult — the caller looks the path up itself.
        case unknown
    }

    /// fileName -> listing; nil when the listing failed.
    private let listed: [String: B2FileListing]?
    /// Paths settled during this import (uploaded, adopted or looked up).
    private var settled: [String: B2FileListing] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var inFlight: Set<String> = []

    init(listing: [B2FileListing]?) {
        listed = listing.map { files in
            Dictionary(files.map { ($0.fileName, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// What is at `path`, once no other item is deciding about it. Obliges the
    /// caller to call `finish` exactly once.
    func claim(_ path: String) async -> Known {
        while inFlight.contains(path) {
            await withCheckedContinuation { waiters[path, default: []].append($0) }
        }
        inFlight.insert(path)
        if let known = settled[path] { return .listed(known) }
        if let listed { return .listed(listed[path]) }
        return .unknown
    }

    /// Release `path`, recording what is now there when known.
    func finish(_ path: String, now: B2FileListing?) {
        if let now { settled[path] = now }
        inFlight.remove(path)
        for waiter in waiters.removeValue(forKey: path) ?? [] {
            waiter.resume()
        }
    }
}
