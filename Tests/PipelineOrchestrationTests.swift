import Testing
import Photos
import Foundation
import SwiftData
import AppKit
@testable import LumiVault

// MARK: - Pipeline Orchestration
//
// Drives the real eight-stage import pipeline end to end through
// `PipelinedImportCoordinator.importFiles`, which feeds the *same*
// `runImportPipeline` the Photos path uses — only the asset source differs.
// That makes the orchestration reachable without the Photos entitlement:
// no service injection, no protocol seams.
//
// SAFETY: every test here MUST route its output to a temporary volume.
// When `targetVolumeIDs` resolves to nothing and B2 is off, the coordinator
// falls back to `Constants.Paths.libraryURL` — the user's real
// `~/Pictures/LumiVault` — and writes photos and a rewritten catalog.json
// into it. `PipelineHarness` always registers a temp volume and asserts the
// resolved destination is inside its own scratch directory, so a future test
// cannot reintroduce that by forgetting a setting.

/// MainActor-isolated box for "the import task has returned".
///
/// Lets a polling test bound its wait on the work finishing instead of on a wall
/// clock, which a blocked MainActor consumes without either side making progress.
/// Both the setter and the reader are MainActor, so no synchronisation is needed.
@MainActor
final class CompletionFlag {
    var value = false
}

/// Owns a scratch directory, an in-memory store, and a registered temp volume.
@MainActor
final class PipelineHarness {
    let root: URL
    let volumeURL: URL
    /// This harness's own catalog.json. The pipeline saves the catalog on every
    /// import; with the production default that save lands on the real
    /// ~/Pictures/LumiVault/catalog.json and replaces a whole archive with two
    /// test files. Pointing target volumes at a temp directory does NOT prevent
    /// this — the catalog save is a separate path.
    let catalogURL: URL
    let volumeID = "test-volume-\(UUID().uuidString)"
    let container: ModelContainer
    let context: ModelContext
    let catalogService = CatalogService()
    let encryptionService = EncryptionService()
    let progress = PhotosImportProgress()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-pipeline-\(UUID().uuidString)", isDirectory: true)
        volumeURL = root.appendingPathComponent("volume", isDirectory: true)
        catalogURL = root.appendingPathComponent("catalog.json")
        try FileManager.default.createDirectory(at: volumeURL, withIntermediateDirectories: true)

        container = try ModelContainer(
            for: ImageRecord.self, AlbumRecord.self, VolumeRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext

        let volume = VolumeRecord(
            volumeID: volumeID,
            label: "TestVolume",
            mountPoint: volumeURL.path,
            bookmarkData: try BookmarkResolver.createBookmark(for: volumeURL)
        )
        context.insert(volume)
        try context.save()
    }

    /// Explicit teardown, called from a `defer` in each test.
    ///
    /// Deliberately NOT `deinit`. With cleanup in `deinit`, ARC is free to release the
    /// harness at its last syntactic use — which under the xcodebuild app host happened
    /// *while* `importFiles` was still reading from `root`, deleting the pipeline's own
    /// source files mid-run and crashing the test host. A `defer` that captures `h`
    /// keeps it alive to the end of the test scope, which is the property we actually
    /// need. (SwiftPM masked this: different timing, same latent bug.)
    func cleanup() {
        // Restore permissions first — a test may have made a directory read-only to
        // force a copy failure, and removeItem cannot recurse into it otherwise.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: volumeURL.path
        )
        try? FileManager.default.removeItem(at: root)
    }

    /// Baseline settings: everything optional off, output pinned to the temp volume.
    func settings(albumName: String = "Trip") -> ImportSettings {
        var s = ImportSettings(albumName: albumName, year: "2026", month: "07", day: "28")
        s.generatePAR2 = false
        s.uploadToB2 = false
        s.encryptFiles = false
        s.detectNearDuplicates = false
        s.targetVolumeIDs = [volumeID]
        return s
    }

    /// Write `count` distinct JPEGs into the scratch directory.
    func makeImages(count: Int, prefix: String = "img") throws -> [URL] {
        var urls: [URL] = []
        for i in 0..<count {
            urls.append(try writeImage(named: "\(prefix)\(i).jpg", seed: i, size: 16 + i))
        }
        return urls
    }

    /// A deterministic solid-colour JPEG. Distinct seeds give distinct SHA-256s.
    @discardableResult
    func writeImage(named name: String, seed: Int, size: Int = 16) throws -> URL {
        let url = root.appendingPathComponent(name)
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        NSColor(
            calibratedRed: CGFloat(seed % 7) / 7.0,
            green: CGFloat((seed * 3) % 5) / 5.0,
            blue: CGFloat((seed * 5) % 11) / 11.0,
            alpha: 1
        ).drawSwatch(in: NSRect(x: 0, y: 0, width: size, height: size))
        image.unlockFocus()

        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let jpeg = try #require(rep.representation(using: .jpeg, properties: [:]))
        try jpeg.write(to: url)
        return url
    }

    /// The album directory the pipeline should have written into.
    var albumDirectory: URL {
        volumeURL.appendingPathComponent("2026/07/28/Trip", isDirectory: true)
    }

    func records() throws -> [ImageRecord] {
        try context.fetch(FetchDescriptor<ImageRecord>())
    }

    func makeCoordinator(b2: FakeB2Bucket? = nil) -> PipelinedImportCoordinator {
        PipelinedImportCoordinator(
            catalogService: catalogService,
            encryptionService: encryptionService,
            catalogURL: catalogURL,
            b2Service: B2Service(session: b2?.session)
        )
    }

    /// `settings`, uploading to the fake bucket.
    func settings(albumName: String = "Trip", b2: FakeB2Bucket) -> ImportSettings {
        var s = settings(albumName: albumName)
        s.uploadToB2 = true
        s.b2Credentials = B2Credentials(applicationKeyId: "k", applicationKey: "s", bucketId: "b", bucketName: "n")
        return s
    }

    /// Fails loudly if anything landed outside the scratch directory — the guard
    /// that keeps a misconfigured test away from the real photo library.
    func assertNothingEscaped(_ locations: [StorageLocation]) {
        #expect(!locations.isEmpty, "no storage location recorded — did the copy stage run?")
        for location in locations {
            #expect(
                location.volumeID == volumeID,
                "wrote to \(location.volumeID) — expected the temp volume, not the real library"
            )
        }
    }
}

@Suite
@MainActor
struct PipelineOrchestrationTests {

    // MARK: - Baseline

    @Test func importPersistsRecordsAlbumAndCatalogAndCopiesBytesToTheVolume() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 3)

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: h.settings(), modelContext: h.context, progress: h.progress
        )

        let records = try h.records()
        #expect(records.count == 3)
        #expect(h.progress.errors.isEmpty)
        #expect(h.progress.filesCataloged == 3)
        #expect(h.progress.filesDropped == 0)

        // The album relationship is what the sidebar reads.
        let albums = try h.context.fetch(FetchDescriptor<AlbumRecord>())
        #expect(albums.count == 1)
        #expect(albums.first?.name == "Trip")
        #expect(albums.first?.images.count == 3)

        // Bytes really landed on the volume, under the date-derived path.
        for record in records {
            let onDisk = h.albumDirectory.appendingPathComponent(record.filename)
            #expect(FileManager.default.fileExists(atPath: onDisk.path), "missing \(record.filename)")
            h.assertNothingEscaped(record.storageLocations)
        }

        // And the portable catalog agrees with the store.
        let catalog = await h.catalogService.currentCatalog()
        let images = catalog.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images ?? []
        #expect(Set(images.map(\.sha256)) == Set(records.map(\.sha256)))
    }

    // MARK: - Optional stages

    @Test func par2StageWritesRecoveryVolumesAndRecordsTheIndexName() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 2)
        var settings = h.settings()
        settings.generatePAR2 = true

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: settings, modelContext: h.context, progress: h.progress
        )

        let records = try h.records()
        #expect(records.count == 2)
        for record in records {
            #expect(!record.par2Filename.isEmpty, "PAR2 index not recorded for \(record.filename)")
            let index = h.albumDirectory.appendingPathComponent(record.par2Filename)
            #expect(FileManager.default.fileExists(atPath: index.path))
        }

        // Recovery volumes must be mirrored alongside the index, not left in staging —
        // that companion copy is what makes an archived file repairable.
        let contents = try FileManager.default.contentsOfDirectory(
            at: h.albumDirectory, includingPropertiesForKeys: nil
        )
        #expect(contents.contains { $0.lastPathComponent.contains(".vol") })
    }

    @Test func encryptionStageStoresCiphertextAndTheKeyMaterialNeededToReadItBack() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)

        let urls = try h.makeImages(count: 2)
        var settings = h.settings()
        settings.encryptFiles = true

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: settings, modelContext: h.context, progress: h.progress
        )

        let records = try h.records()
        #expect(records.count == 2)
        for record in records {
            #expect(record.isEncrypted)
            #expect(record.encryptionKeyId == keyId)
            #expect(record.encryptionNonce != nil)
        }

        // The stored bytes must not be the plaintext JPEG: a file that silently
        // imported unencrypted would still satisfy the record flags above.
        let onDisk = h.albumDirectory.appendingPathComponent(records[0].filename)
        let stored = try Data(contentsOf: onDisk)
        #expect(stored.prefix(2) != Data([0xFF, 0xD8]), "stored file still starts with a JPEG SOI marker")
    }

    /// An album that isn't encrypted still takes a photo archived encrypted
    /// elsewhere, as its encrypted bytes, while its own new photos stay
    /// unencrypted. The encryption stage ran only when the import encrypted new
    /// photos, so that photo was left out of the album.
    @Test func anUnencryptedAlbumTakesAnEncryptedDuplicateAsItsCiphertext() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let urls = try h.makeImages(count: 2)
        let coordinator = h.makeCoordinator()
        var trip = h.settings(albumName: "Trip")
        trip.encryptFiles = true
        try await coordinator.importFiles(urls: [urls[0]], settings: trip, modelContext: h.context, progress: h.progress)
        let archivedRecord = try #require(try h.records().first)

        // Beach isn't encrypted: its import leaves new photos unencrypted.
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: h.progress)

        #expect(archivedRecord.albums.map(\.name).sorted() == ["Beach", "Trip"], "the encrypted photo was left out")
        let archived = try Data(contentsOf: h.albumDirectory.appendingPathComponent(archivedRecord.filename))
        let beach = h.volumeURL.appendingPathComponent("2026/07/28/Beach")
        #expect(try Data(contentsOf: beach.appendingPathComponent(archivedRecord.filename)) == archived)

        let newRecord = try #require(try h.records().first { $0.sha256 != archivedRecord.sha256 })
        #expect(!newRecord.isEncrypted)
        #expect(try Data(contentsOf: beach.appendingPathComponent(newRecord.filename)).prefix(2) == Data([0xFF, 0xD8]))
    }

    /// A duplicate under a key unlocked only for viewing (another Mac's, this
    /// Mac's own still locked) takes that key: it was left out, with advice to
    /// unlock a key that was unlocked. One whose record predates key ids is left
    /// out (which key sealed it isn't known, and the wrong one would put copies
    /// that don't match the archive), with a message that says so.
    @Test func encryptedDuplicatesUseTheKeyTheirRecordNeeds() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let urls = try h.makeImages(count: 2)
        let coordinator = h.makeCoordinator()
        var trip = h.settings(albumName: "Trip")
        trip.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        let records = try h.records()
        let legacy = try #require(records.first)
        let viewed = try #require(records.last)
        legacy.encryptionKeyId = nil

        try await coordinator.importFiles(urls: urls.filter { $0.lastPathComponent == legacy.filename },
                                          settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: h.progress)
        #expect(legacy.albums.map(\.name) == ["Trip"], "re-sealed a record from before key ids with a guessed key")
        let beach = h.volumeURL.appendingPathComponent("2026/07/28/Beach/\(legacy.filename)")
        #expect(!FileManager.default.fileExists(atPath: beach.path))
        #expect(h.progress.errors.contains { $0.contains("didn't record which key sealed it") })

        // Only another Mac's key unlocked: this Mac's own is locked.
        await h.encryptionService.clearKey()
        await h.encryptionService.addKey(key, keyId: keyId)
        try await coordinator.importFiles(urls: urls.filter { $0.lastPathComponent == viewed.filename },
                                          settings: h.settings(albumName: "Cove"),
                                          modelContext: h.context, progress: h.progress)
        #expect(viewed.albums.map(\.name).sorted() == ["Cove", "Trip"], "a key unlocked for viewing went unused")
        let archived = try Data(contentsOf: h.albumDirectory.appendingPathComponent(viewed.filename))
        let cove = h.volumeURL.appendingPathComponent("2026/07/28/Cove/\(viewed.filename)")
        #expect(try Data(contentsOf: cove) == archived)
    }

    /// An archived encrypted photo imported into a second album. The encryption
    /// stage used to skip it as a duplicate, so its plaintext was mirrored into the
    /// new album's folder under a record that says encrypted — and B2 Sync could
    /// upload it from there. Re-encrypted under its recorded nonce, the copy is
    /// byte-for-byte the archived ciphertext.
    @Test func anEncryptedPhotoImportedIntoASecondAlbumIsCopiedEncrypted() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()
        var trip = h.settings(albumName: "Trip")
        trip.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)
        let nonce = record.encryptionNonce

        var beach = h.settings(albumName: "Beach")
        beach.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: beach, modelContext: h.context, progress: h.progress)

        let archived = try Data(contentsOf: h.albumDirectory.appendingPathComponent(record.filename))
        let copied = try Data(contentsOf: h.volumeURL.appendingPathComponent("2026/07/28/Beach/\(record.filename)"))
        #expect(copied == archived, "the second album's copy is not the archived ciphertext")
        #expect(copied.prefix(2) != Data([0xFF, 0xD8]), "plaintext JPEG copied under an encrypted record")
        #expect(record.encryptionNonce == nonce, "the record's nonce changed")
    }

    /// After a passphrase change (or with another Mac's key unlocked too), an
    /// archived photo is re-encrypted with the key its record names, not the
    /// current one — it still reproduces the archived bytes.
    @Test func anEncryptedPhotoIsReencryptedWithItsOwnKeyNotTheCurrentOne() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let salt = Data(repeating: 0x11, count: 32)
        let (oldKey, oldId) = h.encryptionService.deriveKey(passphrase: "old", salt: salt)
        await h.encryptionService.setKey(oldKey, keyId: oldId)
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()
        var trip = h.settings(albumName: "Trip")
        trip.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)

        let (newKey, newId) = h.encryptionService.deriveKey(passphrase: "new", salt: salt)
        await h.encryptionService.setKey(newKey, keyId: newId)   // the old one stays unlocked
        var beach = h.settings(albumName: "Beach")
        beach.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: beach, modelContext: h.context, progress: h.progress)

        let archived = try Data(contentsOf: h.albumDirectory.appendingPathComponent(record.filename))
        let copied = try Data(contentsOf: h.volumeURL.appendingPathComponent("2026/07/28/Beach/\(record.filename)"))
        #expect(copied == archived)
        #expect(record.encryptionKeyId == oldId)
        #expect(Set(record.albums.map(\.name)) == ["Trip", "Beach"])
    }

    /// The same, with its key not unlocked: the bytes can't be reproduced, so
    /// nothing is copied into the second album's folder, and the photo isn't added
    /// to it. Its existing copies are unchanged.
    @Test func anEncryptedPhotoIsNotCopiedAsPlaintextWhenItCantBeReencrypted() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()
        var trip = h.settings(albumName: "Trip")
        trip.encryptFiles = true
        try await coordinator.importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)

        // Its key locked (as after every launch): its bytes can't be reproduced.
        await h.encryptionService.clearKey()
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: h.progress)

        let beachCopy = h.volumeURL.appendingPathComponent("2026/07/28/Beach/\(record.filename)")
        #expect(!FileManager.default.fileExists(atPath: beachCopy.path), "plaintext mirrored under an encrypted record")
        #expect(record.isEncrypted)
        // Not listed in Beach with no file there: deleting it from Trip would then
        // delete its only copy.
        #expect(record.albums.map(\.name) == ["Trip"])
        #expect(!record.storageLocations.contains { $0.relativePath.contains("/Beach/") })
        #expect(h.progress.errors.contains { $0.contains("archived encrypted") })
        #expect(h.progress.errors.contains { $0.contains("wasn't added to Beach") })
    }

    /// Re-encrypted under its recorded nonce, an archived encrypted photo is the
    /// archived file byte for byte. Re-importing its album found that file at the
    /// path under the recorded id — and uploaded every photo again anyway.
    @Test func reimportingAnEncryptedAlbumUploadsNothingAgain() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let b2 = FakeB2Bucket()
        let urls = try h.makeImages(count: 2)
        var trip = h.settings(b2: b2)
        trip.encryptFiles = true

        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        #expect(b2.uploads.count == 2)
        let ids = Set(try h.records().compactMap(\.b2FileId))

        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: trip, modelContext: h.context, progress: h.progress)
        #expect(b2.uploads.count == 2, "re-importing uploaded \(b2.uploads.count - 2) photo(s) again")
        #expect(Set(try h.records().compactMap(\.b2FileId)) == ids)
    }

    /// The same with the photos in two albums: each album has its own file, and the
    /// record's one id is one of them — so the other album's re-import compared
    /// against it, found a different id at its path and uploaded again.
    @Test func reimportingEncryptedPhotosInTwoAlbumsUploadsNothingAgain() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let (key, keyId) = h.encryptionService.deriveKey(
            passphrase: "pipeline-test", salt: Data(repeating: 0x11, count: 32)
        )
        await h.encryptionService.setKey(key, keyId: keyId)
        let b2 = FakeB2Bucket()
        let urls = try h.makeImages(count: 1)
        var trip = h.settings(albumName: "Trip", b2: b2)
        trip.encryptFiles = true
        var beach = h.settings(albumName: "Beach", b2: b2)
        beach.encryptFiles = true
        for settings in [trip, beach, trip, beach] {
            try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: settings,
                                                            modelContext: h.context, progress: h.progress)
        }
        #expect(b2.uploads.count == 2, "re-imports uploaded \(b2.uploads.count - 2) more")
    }

    /// An album that already lists two different photos under one name (from
    /// before duplicates claimed their names) — the file at that path is one of
    /// theirs, which isn't known. Re-importing it copies neither over the other,
    /// and a resync removing one leaves the file; removing both removes it.
    @Test func twoPhotosAlreadySharingANameKeepTheFileAtThatPath() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let archived = try h.writeImage(named: "IMG_1.jpg", seed: 1)
        let coordinator = h.makeCoordinator()
        try await coordinator.importFiles(urls: [archived], settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: h.progress)
        let otherDir = h.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let different = otherDir.appendingPathComponent("IMG_1.jpg")
        try FileManager.default.moveItem(at: try h.writeImage(named: "tmp.jpg", seed: 2), to: different)
        try await coordinator.importFiles(urls: [different], settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: h.progress)
        // The old state: the archived photo listed in Beach too, under the same name.
        let records = try h.records()
        let x = try #require(records.first { $0.albums.contains { $0.name == "Trip" } })
        let y = try #require(records.first { $0 !== x })
        let beach = try #require(y.albums.first)
        x.albums.append(beach)
        let beachFile = h.volumeURL.appendingPathComponent("2026/07/28/Beach/IMG_1.jpg")
        let yBytes = try Data(contentsOf: beachFile)

        for order in [[archived, different], [different, archived]] {
            try await coordinator.importFiles(urls: order, settings: h.settings(albumName: "Beach"),
                                              modelContext: h.context, progress: PhotosImportProgress())
            #expect(try Data(contentsOf: beachFile) == yBytes, "a re-import copied over the other photo's file")
        }

        func resync(removing removed: [ImageRecord]) async throws {
            try await coordinator.resyncAlbum(
                albumRecord: beach,
                delta: AlbumDelta(added: [], removed: removed, untrackable: [], albumMissing: false),
                settings: h.settings(albumName: "Beach"), modelContext: h.context, progress: h.progress,
                mountedVolumes: [(h.volumeID, h.volumeURL)]
            )
        }
        try await resync(removing: [x])
        #expect(FileManager.default.fileExists(atPath: beachFile.path), "removing one deleted the other's file")
        try await resync(removing: [y])
        #expect(!FileManager.default.fileExists(atPath: beachFile.path), "the last one's removal kept the file")
    }

    /// A file already at the photo's path is adopted only when it's plainly the
    /// photo's: unencrypted and the same size. Another size there (another
    /// upload, another Mac's ciphertext) is uploaded over, not recorded as this
    /// photo's.
    @Test(arguments: [true, false])
    func aFileAtThePathIsAdoptedOnlyAtTheRightSize(sameSize: Bool) async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let b2 = FakeB2Bucket()
        let url = try #require(try h.makeImages(count: 1).first)
        let size = try #require((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value)
        let existing = b2.put("2026/07/28/Trip/\(url.lastPathComponent)", size: sameSize ? size : size + 16)

        try await h.makeCoordinator(b2: b2).importFiles(urls: [url], settings: h.settings(b2: b2),
                                                        modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)
        if sameSize {
            #expect(b2.uploads.isEmpty)
            #expect(record.b2FileId == existing)
        } else {
            #expect(b2.uploads == ["2026/07/28/Trip/\(record.filename)"])
            #expect(record.b2FileId != existing, "recorded a file of another size as the photo's")
        }
    }

    /// A photo imported into a second album gets its own B2 file at that album's
    /// path. That album's entry records it, and the record keeps its first album's
    /// — the upload used to take the record over, so deleting the second album
    /// left the photo pointing at a dead file in the first.
    @Test func eachAlbumsEntryRecordsItsOwnB2File() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let b2 = FakeB2Bucket()
        let urls = try h.makeImages(count: 1)
        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: h.settings(albumName: "Trip", b2: b2),
                                                        modelContext: h.context, progress: h.progress)
        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: h.settings(albumName: "Beach", b2: b2),
                                                        modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)
        let tripId = b2.file(at: "2026/07/28/Trip/\(record.filename)")?.id
        let beachId = b2.file(at: "2026/07/28/Beach/\(record.filename)")?.id
        #expect(tripId != nil && beachId != nil && tripId != beachId)

        let albums = await h.catalogService.currentCatalog().years["2026"]?.months["07"]?.days["28"]?.albums
        #expect(albums?["Trip"]?.images.first?.b2FileId == tripId)
        #expect(albums?["Beach"]?.images.first?.b2FileId == beachId)
        #expect(record.b2FileId == tripId, "the second album's upload took the record over")
    }

    /// A catalog from before each entry recorded its own album's file: the photo's
    /// Beach entry has Trip's id. Removing it from Trip (a resync) deletes that
    /// file — and Beach's entry, and the record, are relinked to Beach's own file.
    @Test func removingAPhotoRelinksItsOtherAlbumToThatAlbumsOwnFile() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let b2 = FakeB2Bucket()
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator(b2: b2)
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Trip", b2: b2),
                                          modelContext: h.context, progress: h.progress)
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Beach", b2: b2),
                                          modelContext: h.context, progress: h.progress)
        let record = try #require(try h.records().first)
        let tripId = try #require(b2.file(at: "2026/07/28/Trip/\(record.filename)")?.id)
        let beachId = try #require(b2.file(at: "2026/07/28/Beach/\(record.filename)")?.id)
        await h.catalogService.recordB2FileIds([B2FileIdUpdate(sha256: record.sha256, albumPath: "2026/07/28/Beach",
                                                               fileId: tripId)])   // the old shared id
        let trip = try #require(record.albums.first { $0.name == "Trip" })

        try await coordinator.resyncAlbum(
            albumRecord: trip,
            delta: AlbumDelta(added: [], removed: [record], untrackable: [], albumMissing: false),
            settings: h.settings(albumName: "Trip", b2: b2), modelContext: h.context, progress: h.progress,
            mountedVolumes: [(h.volumeID, h.volumeURL)], b2Credentials: h.settings(b2: b2).b2Credentials
        )

        #expect(b2.file(at: "2026/07/28/Trip/\(record.filename)") == nil, "Trip's file wasn't deleted")
        let beach = await h.catalogService.currentCatalog().years["2026"]?.months["07"]?.days["28"]?.albums["Beach"]
        #expect(beach?.images.first?.b2FileId == beachId, "Beach still records the deleted file")
        #expect(record.b2FileId == beachId)
    }

    /// An album imported with B2 off, then again with it on: the photos it already
    /// listed are uploaded, and their entries record the ids — set on this Mac's
    /// records only, the next hydration erased them, and B2 Sync uploaded again.
    @Test func reimportingAnAlbumRecordsItsNewB2FilesInTheCatalog() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let b2 = FakeB2Bucket()
        let urls = try h.makeImages(count: 2)
        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: h.settings(),
                                                        modelContext: h.context, progress: h.progress)
        try await h.makeCoordinator(b2: b2).importFiles(urls: urls, settings: h.settings(b2: b2),
                                                        modelContext: h.context, progress: h.progress)
        let entries = await h.catalogService.currentCatalog().years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images ?? []
        #expect(entries.count == 2)
        for entry in entries {
            #expect(entry.b2FileId != nil && entry.b2FileId == b2.file(at: "2026/07/28/Trip/\(entry.filename)")?.id)
        }
    }

    /// A duplicate keeps its record's name in every album. In an import where a
    /// different photo has the same name, the two used to share one path on the
    /// volumes and in B2, each overwriting the other. Claimed first, the duplicate
    /// keeps the name and the other photo is renamed; claimed second, it isn't
    /// added to the album: listed beside the other under one name, a resync or
    /// re-import could take the other's file for its own.
    @Test(arguments: [true, false])
    func aDuplicateAndADifferentPhotoWithItsNameDontShareAPath(duplicateFirst: Bool) async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let archived = try h.writeImage(named: "IMG_1.jpg", seed: 1)
        let coordinator = h.makeCoordinator()
        try await coordinator.importFiles(urls: [archived], settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: h.progress)
        let otherDir = h.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let different = otherDir.appendingPathComponent("IMG_1.jpg")
        try FileManager.default.moveItem(at: try h.writeImage(named: "tmp.jpg", seed: 2), to: different)

        let progress = PhotosImportProgress()
        try await coordinator.importFiles(urls: duplicateFirst ? [archived, different] : [different, archived],
                                          settings: h.settings(albumName: "Beach"), modelContext: h.context, progress: progress)

        let beach = h.volumeURL.appendingPathComponent("2026/07/28/Beach")
        let names = try FileManager.default.contentsOfDirectory(atPath: beach.path).sorted()
        let records = try h.records()
        let archivedRecord = try #require(records.first { $0.filename == "IMG_1.jpg" && $0.albums.contains { $0.name == "Trip" } })
        let newRecord = try #require(records.first { $0 !== archivedRecord })
        if duplicateFirst {
            #expect(newRecord.filename != "IMG_1.jpg", "the new photo took the duplicate's name")
            #expect(Set(names) == ["IMG_1.jpg", newRecord.filename])
            #expect(try Data(contentsOf: beach.appendingPathComponent("IMG_1.jpg")) == Data(contentsOf: archived))
            #expect(Set(archivedRecord.albums.map(\.name)) == ["Trip", "Beach"])
        } else {
            #expect(names == ["IMG_1.jpg"])
            #expect(try Data(contentsOf: beach.appendingPathComponent("IMG_1.jpg")) == Data(contentsOf: different),
                    "the duplicate overwrote the other photo's file")
            #expect(archivedRecord.albums.map(\.name) == ["Trip"], "listed twice under one name in Beach")
            #expect(progress.errors.contains { $0.contains("wasn't added to Beach") })
        }
    }

    /// An import set to encrypt while the key is locked (after every launch, until
    /// unlocked) is refused — it stored the files unencrypted, silently.
    @Test func anEncryptedImportWithTheKeyLockedIsRefused() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        var settings = h.settings()
        settings.encryptFiles = true
        await #expect(throws: PipelinedImportCoordinator.EncryptionKeyLockedError.self) {
            try await h.makeCoordinator().importFiles(urls: try h.makeImages(count: 1), settings: settings,
                                                      modelContext: h.context, progress: h.progress)
        }
        #expect(try h.records().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.albumDirectory.path))
    }

    /// A resync that would add photos with encryption on and the key locked is
    /// refused before its removals: refused part-way, it deleted photos and then
    /// couldn't add the ones it was asked to.
    @Test func aResyncThatWouldEncryptWithTheKeyLockedRemovesNothing() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let coordinator = h.makeCoordinator()
        try await coordinator.importFiles(urls: try h.makeImages(count: 1), settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: h.progress)
        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })
        let image = try #require(try h.records().first)

        image.isEncrypted = true   // an encrypted album: the sheet sets its additions to encrypt
        #expect(trip.photosEncryption == true)
        var settings = h.settings(albumName: "Trip")
        settings.encryptFiles = true
        await #expect(throws: PipelinedImportCoordinator.EncryptionKeyLockedError.self) {
            try await coordinator.resyncAlbum(
                albumRecord: trip,
                delta: AlbumDelta(added: [PHAsset()], removed: [image], untrackable: [], albumMissing: false),
                settings: settings, modelContext: h.context, progress: h.progress
            )
        }
        #expect(try h.records().first?.albums.map(\.name) == ["Trip"], "the removal ran before the refusal")
    }

    @Test func conversionStageRenamesToTheConvertedExtensionEverywhere() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 1)
        var settings = h.settings()
        settings.imageFormat = .heic
        settings.maxDimension = .capped(8)

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: settings, modelContext: h.context, progress: h.progress
        )

        let record = try #require(try h.records().first)
        // Regression shape: the record, the catalog and the bytes on disk must all
        // agree on the *converted* name, not the original .jpg.
        #expect(record.filename.hasSuffix(".heic"), "record kept \(record.filename)")
        #expect(FileManager.default.fileExists(
            atPath: h.albumDirectory.appendingPathComponent(record.filename).path))

        let catalog = await h.catalogService.currentCatalog()
        let images = catalog.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images ?? []
        #expect(images.first?.filename == record.filename)
    }

    // MARK: - Deduplication

    @Test func identicalBytesImportedTwiceYieldOneRecordAndOneCatalogEntry() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let first = try h.writeImage(named: "original.jpg", seed: 3)
        let duplicate = h.root.appendingPathComponent("copy.jpg")
        try FileManager.default.copyItem(at: first, to: duplicate)

        try await h.makeCoordinator().importFiles(
            urls: [first, duplicate], settings: h.settings(),
            modelContext: h.context, progress: h.progress
        )

        // `ImageRecord.sha256` is unique, so identical bytes can only ever be one record.
        #expect(try h.records().count == 1)
        let catalog = await h.catalogService.currentCatalog()
        let images = catalog.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images ?? []
        #expect(images.count == 1)
    }

    @Test func reimportingIntoASecondAlbumReusesTheRecordInsteadOfReprocessing() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()

        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Trip"),
            modelContext: h.context, progress: h.progress
        )
        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Beach"),
            modelContext: h.context, progress: h.progress
        )

        let records = try h.records()
        #expect(records.count == 1)

        let catalog = await h.catalogService.currentCatalog()
        let day = catalog.years["2026"]?.months["07"]?.days["28"]
        // The catalog files one sha under both albums even though there is one record.
        #expect(day?.albums["Trip"]?.images.count == 1)
        #expect(day?.albums["Beach"]?.images.count == 1)

        // And SwiftData agrees: the second import adds a membership rather than
        // moving the record out of the first album. While `album` was to-one the
        // record silently left "Trip", which then rendered empty in the sidebar.
        let record = try #require(records.first)
        #expect(Set(record.albums.map(\.name)) == ["Trip", "Beach"])
        for album in try h.context.fetch(FetchDescriptor<AlbumRecord>()) {
            #expect(album.images.count == 1, "\(album.name) lost its image")
        }
    }

    @Test func deletingOneAlbumKeepsAnImageThatStillBelongsToAnother() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()

        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Trip"),
            modelContext: h.context, progress: h.progress
        )
        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Beach"),
            modelContext: h.context, progress: h.progress
        )

        let albums = try h.context.fetch(FetchDescriptor<AlbumRecord>())
        let trip = try #require(albums.first { $0.name == "Trip" })

        // This mirrors what the sidebar's delete flow does: drop images the album
        // was the last home for, then the album itself. Under the old `.cascade`
        // rule deleting either album would have taken the shared image with it.
        for image in trip.images where image.albums.count <= 1 {
            h.context.delete(image)
        }
        h.context.delete(trip)
        try h.context.save()

        let survivors = try h.records()
        #expect(survivors.count == 1, "the image was destroyed with the album it also lived outside of")
        #expect(survivors.first?.albums.map(\.name) == ["Beach"])
    }

    /// The Photos re-sync removal path is the *fourth* place an image is dropped from
    /// an album, and it kept deleting the whole record after multi-album membership
    /// shipped — the same defect the photo-grid, near-duplicate and whole-album paths
    /// were fixed for.
    ///
    /// `resyncAlbum` removes only the resynced album's catalog entry and its files
    /// (`entireAlbum: false`). Deleting the record made the photo vanish from the
    /// other album too, whose entry and bytes were untouched; the next hydration then
    /// re-created it from those entries with no thumbnail and no storage locations,
    /// and the integrity pass called it missing.
    ///
    /// Driven through the real `resyncAlbum`. An empty `delta.added` skips the Photos
    /// leg entirely, so this needs no entitlement, and empty `mountedVolumes` with no
    /// B2 credentials keeps the deletion side effect-free.
    @Test func resyncRemovalKeepsAnImageThatStillBelongsToAnotherAlbum() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 1)
        let coordinator = h.makeCoordinator()

        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Trip"),
            modelContext: h.context, progress: h.progress
        )
        try await coordinator.importFiles(
            urls: urls, settings: h.settings(albumName: "Beach"),
            modelContext: h.context, progress: h.progress
        )

        let albums = try h.context.fetch(FetchDescriptor<AlbumRecord>())
        let trip = try #require(albums.first { $0.name == "Trip" })
        let image = try #require(try h.records().first)
        #expect(image.albums.count == 2, "setup failed — the image is not in both albums")

        // Photos no longer has the asset backing this image, so the resync offers it
        // for removal from Trip.
        try await coordinator.resyncAlbum(
            albumRecord: trip,
            delta: AlbumDelta(added: [], removed: [image], untrackable: [], albumMissing: false),
            settings: h.settings(albumName: "Trip"),
            modelContext: h.context,
            progress: h.progress
        )

        let survivors = try h.records()
        #expect(survivors.count == 1, "the record was deleted although Beach still holds it")
        #expect(survivors.first?.albums.map(\.name) == ["Beach"])

        // Trip's copy is gone, so a location still pointing there is a file
        // reconciliation would look for and fail to find.
        let locations = survivors.first?.storageLocations.map(\.relativePath) ?? []
        #expect(!locations.contains { $0.contains("/Trip/") },
                "a storage location still points at the deleted Trip copy")

        // And Beach's catalog entry is untouched — it is what a restore would rebuild from.
        let catalog = await h.catalogService.currentCatalog()
        let day = catalog.years["2026"]?.months["07"]?.days["28"]
        #expect(day?.albums["Beach"]?.images.count == 1, "Beach lost its catalog entry")
        #expect(day?.albums["Trip"]?.images.isEmpty ?? true, "Trip kept its catalog entry")
    }

    /// The app saves an import's catalog through `SyncCoordinator.saveCatalog(from:)`,
    /// which refuses to recreate a catalog that vanished mid-import. Both of the
    /// pipeline's saves — the catalog sink and a resync with nothing to add — must
    /// go through the saver it is given, and a refused save must be reported (the
    /// resync's was a silent `try?`), never replaced by a plain write.
    @Test func catalogSavesGoThroughTheInjectedSaverAndReportARefusal() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        struct Refused: LocalizedError { var errorDescription: String? { "refused" } }
        final class Calls { var count = 0 }
        let calls = Calls()
        let coordinator = PipelinedImportCoordinator(
            catalogService: h.catalogService,
            encryptionService: h.encryptionService,
            catalogURL: h.catalogURL,
            saveCatalog: { _ in
                calls.count += 1
                throw Refused()
            }
        )

        try await coordinator.importFiles(
            urls: try h.makeImages(count: 1), settings: h.settings(albumName: "Trip"),
            modelContext: h.context, progress: h.progress
        )
        #expect(calls.count == 1)
        #expect(h.progress.errors.contains("Catalog save failed: refused"))
        #expect(!FileManager.default.fileExists(atPath: h.catalogURL.path))

        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })
        h.progress.errors = []
        try await coordinator.resyncAlbum(
            albumRecord: trip,
            delta: AlbumDelta(added: [], removed: [], untrackable: [], albumMissing: false),
            settings: h.settings(albumName: "Trip"),
            modelContext: h.context,
            progress: h.progress
        )
        #expect(calls.count == 2)
        #expect(h.progress.errors == ["Catalog save failed: refused"])
        #expect(!FileManager.default.fileExists(atPath: h.catalogURL.path))
    }

    @Test func deletingTheOnlyAlbumAnImageBelongsToRemovesTheImage() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }

        try await h.makeCoordinator().importFiles(
            urls: try h.makeImages(count: 2), settings: h.settings(albumName: "Trip"),
            modelContext: h.context, progress: h.progress
        )

        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first)
        // The other half of the nullify rule: without explicit cleanup these
        // records would survive as orphans with no album and no route back into
        // the UI, since every view reaches images through an album.
        for image in trip.images where image.albums.count <= 1 {
            h.context.delete(image)
        }
        h.context.delete(trip)
        try h.context.save()

        #expect(try h.records().isEmpty)
    }

    // MARK: - Failure isolation

    @Test func aFailingVolumeCopyIsReportedWithoutDroppingTheImportEntirely() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 2)

        // Make the destination un-writable so the copy stage fails for real.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: h.volumeURL.path
        )

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: h.settings(), modelContext: h.context, progress: h.progress
        )

        // Copy failures surface via `copyError` → progress.errors, and must NOT be
        // promoted to `item.error`: external mirroring and B2 are independent
        // redundancy targets, so a dead drive cannot cancel the rest of the import.
        #expect(!h.progress.errors.isEmpty, "a failed copy must be surfaced to the user")
        #expect(h.progress.errors.contains { $0.contains("Copy failed") })
        // The records still exist — the import was not abandoned.
        #expect(try h.records().count == 2)
        #expect(h.progress.filesDropped == 0)
    }

    /// An archived photo imported into another album, whose copy there failed
    /// everywhere (B2 off): it isn't added to that album. Listed there with nothing
    /// behind it, deleting it from its first album deleted its only copy.
    @Test func anArchivedPhotoWithNoCopyInTheNewAlbumIsntAddedToIt() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 1)
        try await h.makeCoordinator().importFiles(urls: urls, settings: h.settings(albumName: "Trip"),
                                                  modelContext: h.context, progress: h.progress)
        let day = h.volumeURL.appendingPathComponent("2026/07/28")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: day.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: day.path) }

        let progress = PhotosImportProgress()
        try await h.makeCoordinator().importFiles(urls: urls, settings: h.settings(albumName: "Beach"),
                                                  modelContext: h.context, progress: progress)

        let record = try #require(try h.records().first)
        #expect(record.albums.map(\.name) == ["Trip"], "listed in Beach with no copy there")
        #expect(progress.errors.contains { $0.contains("wasn't added to Beach") })
        #expect(progress.filesDropped == 1 && progress.filesDeduplicated == 0)
    }

    /// Every input counted once: a duplicate already in the album as skipped, one
    /// added to a new album as added — counted twice before (re-importing N photos
    /// showed 2N skipped; one added to a second album, as both).
    @Test func duplicatesAreCountedOnce() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 2)
        let coordinator = h.makeCoordinator()
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: PhotosImportProgress())
        let again = PhotosImportProgress()
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: again)
        #expect(again.filesDeduplicated == 2 && again.filesCataloged == 0)
        let elsewhere = PhotosImportProgress()
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: elsewhere)
        #expect(elsewhere.filesDeduplicated == 0 && elsewhere.filesCataloged == 2)
    }

    @Test func anUnreadableSourceFileIsSkippedWithoutStoppingItsSiblings() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let good = try h.writeImage(named: "good.jpg", seed: 1)
        let missing = h.root.appendingPathComponent("never-created.jpg")

        try await h.makeCoordinator().importFiles(
            urls: [good, missing], settings: h.settings(),
            modelContext: h.context, progress: h.progress
        )

        // The healthy file still lands; the broken one is accounted for rather than
        // silently vanishing.
        let records = try h.records()
        #expect(records.count == 1)
        #expect(records.first?.filename == "good.jpg")
        #expect(h.progress.filesDropped + h.progress.filesSkipped >= 1)
    }

    // MARK: - Cancellation

    /// Cancelling is not a reason to lose files that are already archived.
    ///
    /// The bytes for everything the sink cataloged have already been copied to the
    /// volume, so skipping the save left them on disk with nothing in catalog.json
    /// pointing at them — invisible to the app and to a restore — while the caller
    /// was told the import succeeded.
    ///
    /// This also subsumes the former `cancellingMidImportStopsShortOfCatalogingEverything`,
    /// whose single assertion was `filesCataloged < 40` — asserted here by the
    /// `#require` below, alongside three stronger checks. That test cancelled after a
    /// fixed 60 ms sleep, which lands before the first catalog write or after the last
    /// depending on the machine; the poll below is why this one can assert both bounds.
    ///
    /// Neither test calls `settle()` any more. That helper slept 500 ms before
    /// returning, because `runImportPipeline` awaited only the catalog sink: the
    /// detached stages could still be running when the harness released its
    /// `ModelContainer`, and one touching the freed context trapped inside SwiftData
    /// and took the test host down. That was a production defect wearing a test
    /// workaround — the same unawaited stages keep writing into a staging directory
    /// the caller's `defer` has already deleted. `runImportPipeline` now awaits every
    /// stage, so if that regresses this test crashes rather than sleeping through it.
    @Test func cancellingStillPersistsWhatWasAlreadyArchived() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 40)
        var settings = h.settings()
        settings.generatePAR2 = true

        let coordinator = h.makeCoordinator()
        let importFinished = CompletionFlag()
        let task = Task { @MainActor in
            defer { importFinished.value = true }
            try await coordinator.importFiles(
                urls: urls, settings: settings, modelContext: h.context, progress: h.progress
            )
        }

        // Cancel once the sink has actually filed something.
        //
        // Bounded by the import finishing, NOT by a wall clock. `swift test` runs
        // suites in parallel and every `@MainActor` test serialises on the MainActor,
        // so a sibling suite that *blocks* it stalls this sink completely while
        // wall-clock time keeps running. `StoreRecoveryTests` does exactly that: its
        // tests are synchronous and call `SwiftDataContainer.create` on a deliberately
        // corrupt store, and on a CI runner each failed `ModelContainer` open plus
        // CoreData's internal recovery is slow — one case was measured at 9.6s.
        //
        // With a 10s deadline that starvation consumed the whole budget: neither this
        // loop nor the sink ran, the condition was already false when the MainActor
        // freed, and `task.cancel()` fired before anything had been cataloged. Result:
        // `(cataloged → 0) > 0` on main after both #56 and #57 — alternating between
        // the two jobs that run `swift test`, whichever lost the scheduling lottery,
        // which is why it was green on the PRs.
        //
        // The flag is set in a `defer`, so a throwing import ends the loop too; the
        // cap below is only a hang guard and is ~240x the healthy runtime.
        var cancelledMidFlight = false
        let hangGuard = Date().addingTimeInterval(120)
        while Date() < hangGuard {
            if h.progress.filesCataloged > 0 {
                cancelledMidFlight = true
                break
            }
            if importFinished.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        _ = try? await task.value

        let cataloged = h.progress.filesCataloged
        try #require(cataloged > 0, "nothing was cataloged at all — the sink never ran")

        // Only meaningful when we got in before the import finished. If the whole
        // 40-file run completed first the cancel was a no-op, and `cataloged == 40`
        // is correct rather than a drained backlog — the persistence invariants below
        // still hold and are still the point of this test.
        if cancelledMidFlight {
            #expect(cataloged < 40, "cancellation drained the whole backlog")
        }

        // catalog.json must exist and hold exactly what the sink counted.
        let data = try Data(contentsOf: h.catalogURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let catalog = try decoder.decode(Catalog.self, from: data)
        let entries = catalog.years.values
            .flatMap(\.months.values).flatMap(\.days.values).flatMap(\.albums.values)
            .reduce(0) { $0 + $1.images.count }
        #expect(entries == cataloged,
                "catalog.json holds \(entries) of \(cataloged) archived files")

        // And no record may be left without an album: nothing can display it, and
        // `isHydrationStale` counts it against the catalog forever, re-running a full
        // main-thread hydration on every launch.
        let orphans = try h.context.fetch(FetchDescriptor<ImageRecord>())
            .filter { $0.albums.isEmpty }
        #expect(orphans.isEmpty, "\(orphans.count) records left with no album")
    }

    // MARK: - Progress accounting

    @Test func progressCountersReconcileWithWhatWasActuallyPersisted() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 4)

        try await h.makeCoordinator().importFiles(
            urls: urls, settings: h.settings(), modelContext: h.context, progress: h.progress
        )

        // Every input is accounted for exactly once across the outcome buckets —
        // the invariant the completion screen reports against.
        let accounted = h.progress.filesCataloged + h.progress.filesDeduplicated
            + h.progress.filesDropped + h.progress.filesSkipped
        #expect(accounted == urls.count, "counters do not reconcile: \(accounted) vs \(urls.count)")
        #expect(h.progress.filesCataloged == (try h.records().count))
        #expect(h.progress.fraction >= 0 && h.progress.fraction <= 1)
    }
}


// MARK: - Fake B2 bucket

/// An in-memory B2 bucket behind a URLProtocol: authorize, upload URLs, uploads
/// (each a new version under a new id), name listings and file info. Each
/// bucket has its own session, routed by a header, so tests can run in parallel.
final class FakeB2Bucket: @unchecked Sendable {
    struct File: Equatable { let id: String; let size: Int64 }
    private let lock = NSLock()
    private var latest: [String: File] = [:]
    /// Stored bytes by file id, for downloads (uploads and `put(_:data:)`).
    private var bytes: [String: Data] = [:]
    /// Every version not deleted, the superseded ones included (B2 keeps them;
    /// the name listing shows only the newest), in upload order.
    private var versions: [(id: String, name: String, size: Int64)] = []
    private var nextId = 0
    private(set) var uploadedNames: [String] = []
    let key = UUID().uuidString

    init() { FakeB2Protocol.register(self) }

    var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeB2Protocol.self]
        config.httpAdditionalHeaders = ["X-Fake-Bucket": key]
        return URLSession(configuration: config)
    }

    func file(at name: String) -> File? { lock.withLock { latest[name] } }
    var uploads: [String] { lock.withLock { uploadedNames } }

    /// Put a file with these bytes there directly, as another Mac's upload would.
    @discardableResult
    func put(_ name: String, data: Data) -> String {
        let id = put(name, size: Int64(data.count))
        lock.withLock { bytes[id] = data }
        return id
    }

    /// A file version's bytes, as b2_download_file_by_id serves them.
    func download(_ id: String) -> Data? { lock.withLock { bytes[id] } }

    /// Put a file there directly, as another Mac's upload would.
    @discardableResult
    func put(_ name: String, size: Int64) -> String {
        lock.withLock {
            nextId += 1
            let file = File(id: "fake-\(nextId)", size: size)
            latest[name] = file
            versions.append((file.id, name, size))
            return file.id
        }
    }

    func handle(_ request: URLRequest) -> (Int, [String: Any]) {
        let path = request.url?.path ?? ""
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        switch path {
        case let p where p.hasSuffix("/b2_authorize_account"):
            return (200, ["authorizationToken": "t", "apiUrl": "https://api.fake", "downloadUrl": "https://f.fake",
                          "recommendedPartSize": 100_000_000])
        case let p where p.hasSuffix("/b2_get_upload_url"):
            return (200, ["uploadUrl": "https://upload.fake/up", "authorizationToken": "u"])
        case let p where p.hasSuffix("/b2_list_file_names"):
            let prefix = body["prefix"] as? String ?? ""
            let maxCount = body["maxFileCount"] as? Int ?? 10_000
            let files = lock.withLock {
                latest.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }.prefix(maxCount)
                    .map { ["fileId": $0.value.id, "fileName": $0.key, "contentLength": $0.value.size] as [String: Any] }
            }
            return (200, ["files": files, "nextFileName": NSNull()])
        case let p where p.hasSuffix("/b2_delete_file_version"):
            let id = body["fileId"] as? String ?? ""
            let name = body["fileName"] as? String ?? ""
            let deleted: Bool = lock.withLock {
                // B2 rejects a name that isn't the version's; deleting the newest
                // brings back the next-newest at that name.
                guard let index = versions.firstIndex(where: { $0.id == id && $0.name == name }) else { return false }
                versions.remove(at: index)
                if latest[name]?.id == id {
                    latest[name] = versions.last { $0.name == name }.map { File(id: $0.id, size: $0.size) }
                }
                return true
            }
            return deleted ? (200, ["fileId": id, "fileName": name]) : (400, ["code": "file_not_present"])
        case let p where p.hasSuffix("/b2_get_file_info"):
            let id = body["fileId"] as? String ?? ""
            let exists = lock.withLock { versions.contains { $0.id == id } }
            return exists ? (200, ["fileId": id]) : (404, ["code": "not_found"])
        case let p where p.hasSuffix("/up"):
            let name = request.value(forHTTPHeaderField: "X-Bz-File-Name")?.removingPercentEncoding ?? ""
            let size = Int64(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            let id = put(name, size: size)
            lock.withLock {
                uploadedNames.append(name)
                if let body = request.httpBody { bytes[id] = body }
            }
            return (200, ["fileId": id, "fileName": name, "contentSha1": "none"])
        default:
            return (400, ["code": "bad_request"])
        }
    }
}

final class FakeB2Protocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var buckets: [String: FakeB2Bucket] = [:]

    static func register(_ bucket: FakeB2Bucket) { lock.withLock { buckets[bucket.key] = bucket } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "X-Fake-Bucket") ?? ""
        guard let bucket = Self.lock.withLock({ Self.buckets[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        var withBody = request
        if withBody.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            withBody.httpBody = data
        }
        if withBody.url?.path.hasSuffix("/b2_download_file_by_id") == true {
            let id = URLComponents(url: withBody.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "fileId" }?.value ?? ""
            let data = bucket.download(id)
            let response = HTTPURLResponse(url: request.url!, statusCode: data == nil ? 404 : 200,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data ?? Data(#"{"code":"not_found"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let (status, json) = bucket.handle(withBody)
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - B2 upload stage (concurrency, one listing, unchanged bucket layout)
//
// Drives the real pipeline with `uploadToB2` on, against an in-memory B2 bucket
// behind a URLProtocol. Nothing leaves the process: the coordinator's B2Service is
// built on a session whose only protocol class is `FakeB2URLProtocol`, and the
// harness still pins every copy to its temp volume and its own catalog.json.

/// In-memory B2 bucket. Static because URLProtocol instances are created by the
/// loading system; the suite using it is `.serialized`, and no other suite
/// registers this protocol class.
final class FakeB2URLProtocol: URLProtocol, @unchecked Sendable {
    struct Object { let fileId: String; let size: Int }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var _objects: [String: Object] = [:]
        private var _uploadCounts: [String: Int] = [:]
        private var _listPrefixes: [String] = []
        private var _uploadURLRequests = 0
        private var _inFlightUploads = 0
        private var _maxInFlightUploads = 0
        private var nextId = 0
        var uploadLatency: TimeInterval = 0
        /// Album listings (prefix ending in "/") answer 503 when set — the
        /// per-file fallback still lists by full path and must keep working.
        var failAlbumListing = false

        func locked<T>(_ body: (State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(self) }

        var objects: [String: Object] { locked { $0._objects } }
        var uploadCounts: [String: Int] { locked { $0._uploadCounts } }
        var listPrefixes: [String] { locked { $0._listPrefixes } }
        var uploadURLRequests: Int { locked { $0._uploadURLRequests } }
        var maxInFlightUploads: Int { locked { $0._maxInFlightUploads } }

        func seed(_ name: String) {
            locked { $0.nextId += 1; $0._objects[name] = Object(fileId: "seeded-\($0.nextId)", size: 1) }
        }

        fileprivate func list(prefix: String?, start: String?, max: Int) -> (names: [(String, Object)], next: String?) {
            locked { s in
                s._listPrefixes.append(prefix ?? "")
                let all = s._objects.keys.sorted()
                    .filter { prefix == nil || $0.hasPrefix(prefix!) }
                    .filter { start == nil || $0 >= start! }
                let page = Array(all.prefix(max))
                let next = all.count > max ? all[max] : nil
                return (page.map { ($0, s._objects[$0]!) }, next)
            }
        }

        fileprivate func issueUploadURL() -> Int { locked { $0._uploadURLRequests += 1; return $0._uploadURLRequests } }

        fileprivate func beginUpload() {
            locked { $0._inFlightUploads += 1; $0._maxInFlightUploads = Swift.max($0._maxInFlightUploads, $0._inFlightUploads) }
        }

        fileprivate func endUpload(name: String, size: Int) -> String {
            locked { s in
                s._inFlightUploads -= 1
                s.nextId += 1
                let id = "fake-\(s.nextId)"
                s._objects[name] = Object(fileId: id, size: size)
                s._uploadCounts[name, default: 0] += 1
                return id
            }
        }
    }

    nonisolated(unsafe) static var state = State()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped = true }

    override func startLoading() {
        let state = Self.state
        let path = request.url?.path ?? ""
        if path.hasSuffix("/b2_authorize_account") {
            return respond(200, [
                "authorizationToken": "fake-auth", "apiUrl": "https://api.fake-b2.test",
                "downloadUrl": "https://f.fake-b2.test", "recommendedPartSize": 100_000_000
            ])
        }
        if path.hasSuffix("/b2_list_file_names") {
            let body = bodyJSON(from: request) as? [String: Any] ?? [:]
            let prefix = body["prefix"] as? String
            if state.failAlbumListing, prefix?.hasSuffix("/") == true {
                return respond(503, ["code": "service_unavailable", "message": "listing down"])
            }
            let page = state.list(prefix: prefix, start: body["startFileName"] as? String,
                                  max: body["maxFileCount"] as? Int ?? 1000)
            var json: [String: Any] = ["files": page.names.map { name, object in
                ["fileId": object.fileId, "fileName": name, "contentLength": object.size] as [String: Any]
            }]
            json["nextFileName"] = page.next ?? NSNull()
            return respond(200, json)
        }
        if path.hasSuffix("/b2_get_upload_url") {
            let n = state.issueUploadURL()
            return respond(200, ["uploadUrl": "https://pod.fake-b2.test/upload/\(n)", "authorizationToken": "up-\(n)"])
        }
        if path.contains("/upload/") {
            // The header is percent-encoded on the wire; B2 stores the decoded name.
            let encoded = request.value(forHTTPHeaderField: "X-Bz-File-Name") ?? ""
            let name = encoded.removingPercentEncoding ?? encoded
            let size = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            state.beginUpload()
            // Annotated: Xcode 26's compiler doesn't infer a `[weak self]` closure
            // Sendable, and the dispatch queue needs it to be.
            let deliver: @Sendable () -> Void = { [weak self] in
                let id = state.endUpload(name: name, size: size)
                self?.respond(200, ["fileId": id, "fileName": name, "contentSha1": "none"])
            }
            if state.uploadLatency > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + state.uploadLatency, execute: deliver)
            } else {
                deliver()
            }
            return
        }
        respond(404, ["code": "not_found", "message": path])
    }

    private func respond(_ status: Int, _ json: [String: Any]) {
        guard !stopped else { return }
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
@MainActor
struct PipelineB2UploadTests {

    let credentials = B2Credentials(
        applicationKeyId: "fake-key", applicationKey: "fake-secret",
        bucketId: "fake-bucket", bucketName: "fake-bucket-name"
    )

    private func makeB2Service() -> B2Service {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeB2URLProtocol.self]
        return B2Service(session: URLSession(configuration: config))
    }

    private func coordinator(_ h: PipelineHarness, b2: B2Service) -> PipelinedImportCoordinator {
        PipelinedImportCoordinator(
            catalogService: h.catalogService, encryptionService: h.encryptionService,
            catalogURL: h.catalogURL, b2Service: b2
        )
    }

    private func b2Settings(_ h: PipelineHarness, album: String = "Trip", par2: Bool = true) -> ImportSettings {
        var s = h.settings(albumName: album)
        s.generatePAR2 = par2
        s.uploadToB2 = true
        s.b2Credentials = credentials
        return s
    }

    /// The full set of remote names one record should produce: the file plus its
    /// PAR2 index and volume, under the date/album prefix — the layout existing
    /// buckets already use.
    private func expectedRemoteNames(for record: ImageRecord, album: String) throws -> Set<String> {
        let base = "2026/07/28/\(album)"
        var names: Set<String> = ["\(base)/\(record.filename)"]
        if !record.par2Filename.isEmpty {
            let names2 = RedundancyService.par2SetFilenames(logicalName: record.filename, dataSize: Int(record.sizeBytes))
            #expect(names2.index == record.par2Filename)
            names.insert("\(base)/\(names2.index)")
            names.insert("\(base)/\(names2.volume)")
        }
        return names
    }

    @Test func everyFileAndCompanionIsUploadedOnceUnderTheExistingLayout() async throws {
        FakeB2URLProtocol.state = .init()
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 6)

        try await coordinator(h, b2: makeB2Service()).importFiles(
            urls: urls, settings: b2Settings(h), modelContext: h.context, progress: h.progress
        )

        let state = FakeB2URLProtocol.state
        let records = try h.records()
        #expect(records.count == 6)
        #expect(h.progress.errors.isEmpty, "\(h.progress.errors)")
        #expect(h.progress.filesUploaded == 6)

        var expected = Set<String>()
        for record in records { expected.formUnion(try expectedRemoteNames(for: record, album: "Trip")) }
        #expect(Set(state.objects.keys) == expected)
        #expect(state.uploadCounts.values.allSatisfy { $0 == 1 }, "re-uploaded: \(state.uploadCounts.filter { $0.value > 1 })")

        // Each record's b2FileId is the id B2 assigned to *its* file, and the
        // catalog carries the same id.
        let catalog = await h.catalogService.currentCatalog()
        let entries = catalog.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images ?? []
        for record in records {
            let object = try #require(state.objects["2026/07/28/Trip/\(record.filename)"])
            #expect(record.b2FileId == object.fileId)
            #expect(entries.first { $0.sha256 == record.sha256 }?.b2FileId == object.fileId)
        }

        // One listing of the album folder, instead of an existence check per file
        // and per companion (18 here).
        #expect(state.listPrefixes == ["2026/07/28/Trip/"])
        // Upload URLs are reused: at most one per concurrent upload, not one per file.
        #expect(state.uploadURLRequests <= Constants.Media.b2UploadConcurrency)
    }

    /// A second Mac (fresh store) importing the same album finds everything in
    /// the bucket: nothing is re-uploaded and each record gets the existing id
    /// from the listing. The album name has a space, so this also pins that the
    /// listing prefix and the stored names agree on the raw (unencoded) path.
    @Test func filesAlreadyInTheBucketAreSkippedAndTheirIdsBackfilled() async throws {
        FakeB2URLProtocol.state = .init()
        let album = "Summer Trip"

        let first = try PipelineHarness()
        defer { first.cleanup() }
        let urls = try first.makeImages(count: 4)
        try await coordinator(first, b2: makeB2Service()).importFiles(
            urls: urls, settings: b2Settings(first, album: album), modelContext: first.context, progress: first.progress
        )
        let afterFirst = FakeB2URLProtocol.state.uploadCounts
        #expect(afterFirst.count == 12)
        #expect(afterFirst.keys.allSatisfy { $0.hasPrefix("2026/07/28/Summer Trip/") })

        let second = try PipelineHarness()
        defer { second.cleanup() }
        for url in urls {
            try FileManager.default.copyItem(at: url, to: second.root.appendingPathComponent(url.lastPathComponent))
        }
        let secondURLs = urls.map { second.root.appendingPathComponent($0.lastPathComponent) }
        try await coordinator(second, b2: makeB2Service()).importFiles(
            urls: secondURLs, settings: b2Settings(second, album: album), modelContext: second.context, progress: second.progress
        )

        let state = FakeB2URLProtocol.state
        #expect(state.uploadCounts == afterFirst, "second import re-uploaded files already in the bucket")
        #expect(second.progress.errors.isEmpty, "\(second.progress.errors)")
        for record in try second.records() {
            #expect(record.b2FileId == state.objects["2026/07/28/\(album)/\(record.filename)"]?.fileId)
        }
    }

    @Test func uploadsOverlapButStayWithinTheConcurrencyLimit() async throws {
        FakeB2URLProtocol.state = .init()
        FakeB2URLProtocol.state.uploadLatency = 0.15
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 8)

        try await coordinator(h, b2: makeB2Service()).importFiles(
            urls: urls, settings: b2Settings(h, par2: false), modelContext: h.context, progress: h.progress
        )

        let state = FakeB2URLProtocol.state
        #expect(state.uploadCounts.count == 8)
        #expect(state.maxInFlightUploads > 1, "uploads never overlapped")
        #expect(state.maxInFlightUploads <= Constants.Media.b2UploadConcurrency)
        #expect(try h.records().allSatisfy { $0.b2FileId != nil })
    }

    /// Byte-identical photos in one import resolve to one stored file. With
    /// uploads running concurrently, both copies must still upload it once.
    @Test func identicalBytesInOneImportUploadOnceEvenWhenConcurrent() async throws {
        FakeB2URLProtocol.state = .init()
        FakeB2URLProtocol.state.uploadLatency = 0.15
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let original = try h.writeImage(named: "same.jpg", seed: 3)
        let copy = h.root.appendingPathComponent("same-copy.jpg")
        try FileManager.default.copyItem(at: original, to: copy)

        try await coordinator(h, b2: makeB2Service()).importFiles(
            urls: [original, copy], settings: b2Settings(h), modelContext: h.context, progress: h.progress
        )

        let state = FakeB2URLProtocol.state
        #expect(try h.records().count == 1)
        #expect(state.uploadCounts.count == 3) // file + .par2 + .vol
        #expect(state.uploadCounts.values.allSatisfy { $0 == 1 }, "\(state.uploadCounts)")
        #expect(h.progress.errors.isEmpty, "\(h.progress.errors)")
        // The new photo reaches the catalog first, so each copy is counted once,
        // as added and as a duplicate — uploads finish in any order.
        #expect(h.progress.filesCataloged == 1 && h.progress.filesDeduplicated == 1,
                "cataloged \(h.progress.filesCataloged), duplicates \(h.progress.filesDeduplicated)")
    }

    /// If the album listing fails, the stage falls back to per-file existence
    /// checks — the behaviour it always had — rather than failing the import.
    @Test func aFailedAlbumListingFallsBackToPerFileChecks() async throws {
        FakeB2URLProtocol.state = .init()
        FakeB2URLProtocol.state.failAlbumListing = true
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 3)

        try await coordinator(h, b2: makeB2Service()).importFiles(
            urls: urls, settings: b2Settings(h), modelContext: h.context, progress: h.progress
        )

        let state = FakeB2URLProtocol.state
        #expect(h.progress.errors.isEmpty, "\(h.progress.errors)")
        #expect(state.uploadCounts.count == 9)
        #expect(state.uploadCounts.values.allSatisfy { $0 == 1 })
        // The failed album listing, then one exact-path check per file and companion.
        #expect(state.listPrefixes.filter { !$0.hasSuffix("/") }.count == 9)
        #expect(try h.records().allSatisfy { $0.b2FileId != nil })
    }

    /// The PAR2 stage predicts its set's file names instead of listing staging.
    /// The prediction must match what generation actually writes, or companions
    /// would silently stop being mirrored.
    @Test(arguments: [1, 4096, 8195, 95 * 4096 - 100, 2_100_000])
    func predictedPAR2NamesMatchTheFilesGenerationWrites(size: Int) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-par2-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("staged.bin")
        try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: fileURL)

        let logical = "IMG 0001~abcd1234.heic"
        let index = try RedundancyService().generatePAR2(for: fileURL, outputDirectory: dir, logicalName: logical)
        let written = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".par2") })
        let predicted = RedundancyService.par2SetFilenames(logicalName: logical, dataSize: size)

        #expect(written == [predicted.index, predicted.volume])
        let carried = PipelinedImportCoordinator.par2CompanionURLs(
            index: index, protecting: fileURL, logicalName: logical, staging: dir
        )
        #expect(Set(carried.map(\.lastPathComponent)) == written)
    }
}

/// Imports with no settings form (files you drag in, album re-syncs) take their
/// B2 choice from `ImportSettings.applyArchiveDefaults`; every import's
/// encryption from the default and the album (`ImportSettings.encryptionDecision`).
@MainActor
struct ArchiveDefaultsTests {
    private let creds = B2Credentials(applicationKeyId: "k", applicationKey: "s", bucketId: "b", bucketName: "n")

    private func applied(b2Enabled: Bool, creds: B2Credentials?) -> ImportSettings {
        var settings = ImportSettings(albumName: "A", year: "2026", month: "12", day: "13")
        settings.applyArchiveDefaults(b2Enabled: b2Enabled, b2Credentials: creds)
        return settings
    }

    /// Credentials stay saved when B2 uploads are turned off; they used to upload anyway.
    @Test func savedCredentialsDoNotUploadWithB2TurnedOff() {
        let settings = applied(b2Enabled: false, creds: creds)
        #expect(!settings.uploadToB2)
        #expect(settings.b2Credentials == nil)
    }

    @Test func uploadsWithB2OnAndCredentials() {
        let settings = applied(b2Enabled: true, creds: creds)
        #expect(settings.uploadToB2)
        #expect(settings.b2Credentials?.bucketId == "b")
        #expect(!applied(b2Enabled: true, creds: nil).uploadToB2)
    }

    /// Import Defaults: what an album re-sync uses (it has no form), and what the
    /// Photos import's form starts from. A re-sync used to keep originals whatever
    /// the defaults said.
    @Test func importDefaultsApply() throws {
        let suite = "ImportDefaultsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var unset = ImportSettings(albumName: "A", year: "2026", month: "12", day: "17")
        unset.applyImportDefaults(from: defaults)
        #expect(unset.imageFormat == .original)
        #expect(unset.jpegQuality == 0.85)
        #expect(unset.maxDimension == .original)
        #expect(unset.generatePAR2)
        #expect(unset.detectNearDuplicates)
        #expect(unset.nearDuplicateThreshold == Constants.Dedup.nearDuplicateThreshold)

        defaults.set(ImageFormat.jpeg.rawValue, forKey: "importFormat")
        defaults.set(0.6, forKey: "importJpegQuality")
        defaults.set(2048, forKey: "importMaxDimension")
        defaults.set(false, forKey: "importGeneratePAR2")
        defaults.set(false, forKey: "importDetectNearDuplicates")
        defaults.set(7, forKey: "importNearDuplicateThreshold")
        var set = ImportSettings(albumName: "A", year: "2026", month: "12", day: "17")
        set.includeVideos = false
        set.applyImportDefaults(from: defaults)
        #expect(set.imageFormat == .jpeg)
        #expect(set.jpegQuality == 0.6)
        #expect(set.maxDimension == .capped(2048))
        #expect(!set.generatePAR2)
        #expect(!set.detectNearDuplicates)
        #expect(set.nearDuplicateThreshold == 7)
        // Left to the caller: a re-sync adds whatever the album holds.
        #expect(!set.includeVideos)
    }

    /// The volumes an import treats as connected: those whose bookmarks resolve.
    /// One whose folder is gone (a disconnected drive) or whose bookmark is
    /// unreadable is left out.
    @Test func connectedVolumesAreThoseThatResolve() throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let goneURL = h.root.appendingPathComponent("gone", isDirectory: true)
        try FileManager.default.createDirectory(at: goneURL, withIntermediateDirectories: true)
        let gone = VolumeRecord(label: "Gone", mountPoint: goneURL.path,
                                bookmarkData: try BookmarkResolver.createBookmark(for: goneURL))
        try FileManager.default.removeItem(at: goneURL)
        h.context.insert(gone)
        h.context.insert(VolumeRecord(label: "Junk", mountPoint: "/Volumes/Junk", bookmarkData: Data([0, 1, 2])))
        let volumes = try h.context.fetch(FetchDescriptor<VolumeRecord>())
        #expect(volumes.count == 3)
        #expect(StorageResolver.connectedVolumeIDs(volumes) == [h.volumeID])
    }

    /// Saved B2 credentials count as archive storage only while B2 uploads are
    /// on: the Photos import counted them with uploads off, and never warned.
    @Test func archiveStorageNeedsB2OnOrAConnectedVolume() throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let connected = try h.context.fetch(FetchDescriptor<VolumeRecord>())
        #expect(!StorageResolver.hasArchiveStorage(b2Enabled: false, b2CredentialsSaved: true, volumes: []))
        #expect(!StorageResolver.hasArchiveStorage(b2Enabled: true, b2CredentialsSaved: false, volumes: []))
        #expect(StorageResolver.hasArchiveStorage(b2Enabled: true, b2CredentialsSaved: true, volumes: []))
        #expect(StorageResolver.hasArchiveStorage(b2Enabled: false, b2CredentialsSaved: false, volumes: connected))
    }

    /// Whether an album's photos are encrypted: what an import that isn't
    /// encrypted asks about before adding to it.
    @Test func anAlbumsPhotosEncryption() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        try await h.makeCoordinator().importFiles(urls: try h.makeImages(count: 2), settings: h.settings(albumName: "Trip"),
                                                  modelContext: h.context, progress: h.progress)
        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })

        #expect(trip.photosEncryption == false)

        // One encrypted photo of two is a tie, which counts as encrypted.
        try #require(try h.records().first).isEncrypted = true
        #expect(trip.photosEncryption == true)

        // The lookup the sheets use finds it as the pipeline does.
        #expect(AlbumRecord.existing(name: "Trip", year: trip.year, month: trip.month, day: trip.day,
                                     in: h.context) === trip)
    }

    /// By majority: a few stragglers don't flip an album. An unencrypted album
    /// that 1.2.1 added a few encrypted photos to stays unencrypted, and an
    /// encrypted one with an unencrypted big video stays encrypted. A tie counts
    /// as encrypted; a deleted photo doesn't count.
    @Test func anAlbumsEncryptionIsWhatMostOfItsPhotosHave() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        try await h.makeCoordinator().importFiles(urls: try h.makeImages(count: 4), settings: h.settings(albumName: "Trip"),
                                                  modelContext: h.context, progress: h.progress)
        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })
        let photos = try h.records()
        #expect(photos.count == 4)

        photos[0].isEncrypted = true
        #expect(trip.photosEncryption == false, "one encrypted photo of four flipped the album")
        photos[1].isEncrypted = true
        #expect(trip.photosEncryption == true, "a tie counts as encrypted")
        photos[2].isEncrypted = true
        #expect(trip.photosEncryption == true)

        // Deleted (not yet saved) photos don't count: 1 encrypted of 2 left... then 0 of 1.
        h.context.delete(photos[0])
        h.context.delete(photos[1])
        #expect(trip.photosEncryption == true, "1 of 2 live photos encrypted is a tie")
        h.context.delete(photos[2])
        #expect(trip.photosEncryption == false, "a deleted encrypted photo still counted")
    }

    /// Files over the 2 GB limit are stored unencrypted whatever the album, so
    /// they don't vote: an encrypted album of big videos stays encrypted.
    @Test func filesOverTheEncryptionLimitDontCount() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        try await h.makeCoordinator().importFiles(urls: try h.makeImages(count: 5), settings: h.settings(albumName: "Trip"),
                                                  modelContext: h.context, progress: h.progress)
        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })
        let photos = try h.records()
        photos[0].isEncrypted = true
        photos[1].isEncrypted = true
        for big in photos[2...] { big.sizeBytes = Constants.Media.encryptionSizeLimit + 1 }
        #expect(trip.photosEncryption == true, "three unencrypted big videos outvoted two encrypted photos")

        photos[0].isEncrypted = false
        photos[1].isEncrypted = false
        #expect(trip.photosEncryption == false)
        for small in photos[0...1] { small.sizeBytes = Constants.Media.encryptionSizeLimit + 1 }
        #expect(trip.photosEncryption == nil, "only big files: the album has no encryption of its own")
    }

    /// Photos filed in other albums too keep the encryption they were first
    /// archived with, so they don't vote while the album has photos of its own:
    /// two unencrypted duplicates outvoted an encrypted album's one photo. An
    /// album with none of its own goes by all its photos (it read as new, and
    /// turned encrypted). Photos a resync is about to remove don't vote.
    @Test func sharedAndLeavingPhotosDontVote() async throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let urls = try h.makeImages(count: 3)
        let coordinator = h.makeCoordinator()
        try await coordinator.importFiles(urls: urls, settings: h.settings(albumName: "Trip"),
                                          modelContext: h.context, progress: h.progress)
        try await coordinator.importFiles(urls: Array(urls[1...]), settings: h.settings(albumName: "Beach"),
                                          modelContext: h.context, progress: h.progress)
        let trip = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Trip" })
        let only = try #require(try h.records().first { $0.albums.count == 1 })
        only.isEncrypted = true
        #expect(trip.photosEncryption == true, "photos also filed in Beach outvoted Trip's own")
        #expect(trip.photosEncryption(excluding: [only]) == false, "a photo being removed still voted")

        // Beach holds only photos Trip holds too: all of them vote.
        let beach = try #require(try h.context.fetch(FetchDescriptor<AlbumRecord>()).first { $0.name == "Beach" })
        #expect(beach.photosEncryption == false, "an album of shared photos read as new")
    }

    /// An empty album has no encryption of its own, and the lookup finds nothing
    /// for an album that doesn't exist.
    @Test func anEmptyAlbumHasNoEncryption() throws {
        let h = try PipelineHarness()
        defer { h.cleanup() }
        let empty = AlbumRecord(name: "Empty", year: "2026", month: "12", day: "13")
        h.context.insert(empty)
        #expect(empty.photosEncryption == nil)
        #expect(AlbumRecord.existing(name: "Nope", year: "2026", month: "12", day: "13", in: h.context) == nil)
    }

    /// With encryption on by default (or the Photos import's switch on), every
    /// import is encrypted, album updates included. Off, imports are stored
    /// unencrypted, except that adding to an album whose photos are encrypted asks
    /// first. The previous rule let an album keep its own encryption, which locked
    /// nothing for an unencrypted album, but couldn't encrypt it either.
    @Test func encryptionFollowsTheDefaultAndAsksForEncryptedAlbums() {
        typealias D = ImportSettings.EncryptionDecision
        for album in [nil, false, true] as [Bool?] {
            #expect(ImportSettings.encryptionDecision(importEncrypts: true, albumEncrypted: album) == D.encrypt)
        }
        #expect(ImportSettings.encryptionDecision(importEncrypts: false, albumEncrypted: nil) == D.plaintext)
        #expect(ImportSettings.encryptionDecision(importEncrypts: false, albumEncrypted: false) == D.plaintext)
        #expect(ImportSettings.encryptionDecision(importEncrypts: false, albumEncrypted: true) == D.ask)
    }

    /// Decided again after the catalog wait. An encrypted import, or a "yes" when
    /// asked, encrypts; a "no" adds unencrypted. An album a sync turned encrypted
    /// while an unencrypted import waited, with nobody asked, is refused rather
    /// than given plaintext without a word.
    @Test func additionsAreDecidedAgainAfterTheWait() {
        let decide = ImportSettings.encryptsAdditions
        #expect(decide(true, true, nil) == true)
        #expect(decide(true, false, false) == true, "with the default on, everything is encrypted")
        #expect(decide(false, true, true) == true)
        #expect(decide(false, false, true) == true, "a yes holds even if the album changed")
        #expect(decide(false, true, false) == false)
        #expect(decide(false, nil, nil) == false)
        #expect(decide(false, false, nil) == false)
        #expect(decide(false, true, nil) == nil, "an album turned encrypted got plaintext without asking")
    }

    @Test func lockedKeyMessageSaysToUnlock() {
        let message = PipelinedImportCoordinator.EncryptionKeyLockedError().errorDescription ?? ""
        #expect(message.contains("Unlock it in Settings > Encryption"))
        #expect(!message.contains("turn encryption off"))
    }
}
