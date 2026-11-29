import Testing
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

    func makeCoordinator() -> PipelinedImportCoordinator {
        PipelinedImportCoordinator(
            catalogService: catalogService,
            encryptionService: encryptionService,
            catalogURL: catalogURL
        )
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
            let deliver = { [weak self] in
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
