import Testing
import Foundation
import SwiftData
import os
@testable import LumiVault

// MARK: - SyncCoordinator distribution
//
// PR #55 listed `pushAfterLocalChange` as untestable because `SyncCoordinator`
// had no init — every service was a hardcoded `let x = XService()` and the
// catalog path came straight from `Constants.Paths.resolvedCatalogURL`.
//
// The init added alongside these tests follows the pattern already used by
// `SettingsSyncService.init(syncURL:defaultsSuiteName:)` and `SyncService`'s
// test-only init. The catalog URL in particular is not an isolation nicety:
// `pushAfterLocalChange` *reads* and `restoreCatalog` *writes* that path, so
// without the seam these tests would rewrite the user's real
// ~/Pictures/LumiVault/catalog.json.

@Suite
@MainActor
struct SyncCoordinatorTests {

    @MainActor
    final class Fixture {
        let root: URL
        let catalogURL: URL
        let volumeURL: URL
        let defaults: UserDefaults
        let suiteName: String
        let catalogService = CatalogService()
        let backupService = CatalogBackupService()
        let container: ModelContainer

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("lumivault-synccoord-\(UUID().uuidString)", isDirectory: true)
            catalogURL = root.appendingPathComponent("catalog.json")
            volumeURL = root.appendingPathComponent("volume", isDirectory: true)
            try FileManager.default.createDirectory(at: volumeURL, withIntermediateDirectories: true)

            suiteName = "lumivault.synccoord.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suiteName) ?? .standard

            container = try ModelContainer(
                for: ImageRecord.self, AlbumRecord.self, VolumeRecord.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        /// Pass a fresh `catalogService` to model a relaunch: a new process starts
        /// with nothing loaded, while defaults and files carry over.
        func makeCoordinator(catalogReady: Bool = true, catalogService: CatalogService? = nil) -> SyncCoordinator {
            let coordinator = SyncCoordinator(
                catalogService: catalogService ?? self.catalogService,
                backupService: backupService,
                settingsSyncService: SettingsSyncService(
                    syncURL: root.appendingPathComponent("settings.json"),
                    defaultsSuiteName: suiteName
                ),
                catalogURL: catalogURL,
                defaults: defaults,
                catalogReady: catalogReady
            )
            coordinator.modelContainer = container
            return coordinator
        }

        /// Register a volume so `resolveVolumeSnapshots` has something to resolve.
        func registerVolume(id: String = "vol-1") throws {
            let record = VolumeRecord(
                volumeID: id, label: "TestVolume", mountPoint: volumeURL.path,
                bookmarkData: try BookmarkResolver.createBookmark(for: volumeURL)
            )
            container.mainContext.insert(record)
            try container.mainContext.save()
        }

        func seedCatalogOnDisk(album: String = "Trip") throws {
            let image = CatalogImage(
                filename: "one.heic", sha256: "aa11", sizeBytes: 10, par2Filename: ""
            )
            let catalog = Catalog(
                version: 1, lastUpdated: .now,
                years: ["2026": CatalogYear(months: ["07": CatalogMonth(
                    days: ["28": CatalogDay(albums: [album: CatalogAlbum(addedAt: .now, images: [image])])]
                )])]
            )
            try catalog.save(to: catalogURL)
        }
    }

    // MARK: - Launch catalog gate

    /// Catalog entries on disk, as album name -> image shas.
    private func albumsOnDisk(_ f: Fixture) throws -> [String: [String]] {
        let catalog = try Catalog.load(from: f.catalogURL)
        var albums: [String: [String]] = [:]
        for year in catalog.years.values {
            for month in year.months.values {
                for day in month.days.values {
                    for (name, album) in day.albums { albums[name, default: []] += album.images.map(\.sha256) }
                }
            }
        }
        return albums
    }

    /// A backup catalog with one album, written somewhere other than the
    /// coordinator's catalog path.
    private func writeBackup(_ f: Fixture, album: String = "Restored") throws -> URL {
        let backupURL = f.root.appendingPathComponent("backup-\(UUID().uuidString).json")
        let image = CatalogImage(filename: "r.heic", sha256: "cc33", sizeBytes: 5, par2Filename: "")
        try Catalog(
            version: 1, lastUpdated: .now,
            years: ["2025": CatalogYear(months: ["01": CatalogMonth(
                days: ["02": CatalogDay(albums: [album: CatalogAlbum(addedAt: .now, images: [image])])]
            )])]
        ).save(to: backupURL)
        return backupURL
    }

    /// Make catalog.json undecodable and impossible to repair: garbage bytes, and
    /// no PAR2 sidecars to rebuild it from.
    private func breakCatalogBeyondRepair(_ f: Fixture) throws {
        try Data("{ this is not a catalog".utf8).write(to: f.catalogURL)
        for name in try FileManager.default.contentsOfDirectory(atPath: f.root.path)
        where name.hasPrefix("catalog.json.") && name.hasSuffix(".par2") {
            try FileManager.default.removeItem(at: f.root.appendingPathComponent(name))
        }
    }

    /// Launch's catalog load runs off the main thread, so the UI is live before
    /// the shared catalog is loaded. A delete in that window used to save the
    /// still-empty shared catalog over catalog.json, wiping every album. It must
    /// run after the launch load — which it starts itself if nothing has, so it
    /// cannot hang when no main window ran `setup()`.
    @Test(.timeLimit(.minutes(1)))
    func catalogWritesRunAfterTheLaunchLoadAndStartItIfNeeded() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)

        // Nothing has called setup() or loadCatalogAtLaunch().
        try await finishes {
            try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Beach", year: "2026", month: "07", day: "28") }
        }

        #expect(coordinator.isCatalogReady)
        // Trip survived; the delete still happened (as a tombstone for Beach).
        #expect(try albumsOnDisk(f) == ["Trip": ["aa11"]])
        let tombstones = try Catalog.load(from: f.catalogURL).deletions ?? []
        #expect(tombstones.map(\.album) == ["Beach"])
    }

    /// The Photos import picker marks albums already archived using these counts.
    /// Read before the launch load, they were empty and every album showed as new.
    @Test(.timeLimit(.minutes(1)))
    func importPickerAlbumCountsWaitForTheLaunchLoad() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)

        let counts = try await finishes { await coordinator.catalogAlbumCounts() }
        #expect(counts == ["Trip": 1])
    }

    /// Restore (and Sync Now, and the integrity heal) are reachable from Settings
    /// with no main window. They must not wait for a launch nobody started.
    @Test(.timeLimit(.minutes(1)))
    func restoreWorksWithoutAnyWindowHavingRunSetup() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)

        let backup = try writeBackup(f)
        let restored = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        #expect(restored.years["2025"]?.months["01"]?.days["02"]?.albums["Restored"] != nil)
        #expect(try albumsOnDisk(f) == ["Restored": ["cc33"]])
    }

    /// Launch verifies — and repairs from the PAR2 sidecar — before loading, and
    /// only then opens the gate.
    @Test(.timeLimit(.minutes(1)))
    func launchLoadRepairsADamagedCatalogBeforeOpeningTheGate() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        var damaged = try Data(contentsOf: f.catalogURL)
        damaged[damaged.count / 2] ^= 0xFF
        try damaged.write(to: f.catalogURL)

        let coordinator = f.makeCoordinator(catalogReady: false)
        #expect(!coordinator.isCatalogReady)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        #expect(coordinator.isCatalogReady)
        #expect(!coordinator.isCatalogUnavailable)
        #expect(coordinator.catalogIntegrity == .repaired)
        let loaded = await f.catalogService.currentCatalog()
        #expect(loaded.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images.map(\.sha256) == ["aa11"])
        // Hydrated into the store as part of the same launch step.
        #expect(try f.container.mainContext.fetchCount(FetchDescriptor<ImageRecord>()) == 1)
    }

    /// Review scenario: catalog.json is damaged, so launch is repairing it when
    /// the user starts an import. The repair writes back the bytes it read before
    /// the import, so an import that saved during the repair lost its album. The
    /// import's catalog comes from `loadCatalogForImport`, which returns only
    /// after verify + repair + load — so the import builds on the repaired
    /// catalog and its save is the last write.
    @Test(.timeLimit(.minutes(1)))
    func anImportStartedDuringLaunchRepairIsNotOverwrittenByTheRepair() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        var damaged = try Data(contentsOf: f.catalogURL)
        damaged[damaged.count / 2] ^= 0xFF
        try damaged.write(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)

        // The import asks for the catalog before launch has done anything.
        let importService = CatalogService()
        try await finishes { try await coordinator.loadCatalogForImport(into: importService) }
        #expect(coordinator.catalogIntegrity == .repaired, "the import got the catalog before the repair finished")
        #expect(await importService.currentCatalog().years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] != nil)

        // It adds its album and saves, as the pipeline's catalog sink does.
        await importService.addImage(
            CatalogImage(filename: "new.heic", sha256: "bb22", sizeBytes: 3, par2Filename: ""),
            toAlbum: "New", year: "2026", month: "07", day: "28"
        )
        try await importService.save(to: f.catalogURL)

        // Launch finishing, or another window asking for it, rewrites nothing.
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(try albumsOnDisk(f) == ["Trip": ["aa11"], "New": ["bb22"]])
        #expect(Catalog.verifyIntegrity(at: f.catalogURL) == .valid)
    }

    /// A catalog that cannot be read or repaired used to open the gate anyway,
    /// with an empty in-memory catalog: the first write saved that over the
    /// original and the push carried it to every volume. Now writes, pushes and
    /// imports are refused and the file is left exactly as it was, until a
    /// restore replaces it.
    @Test(.timeLimit(.minutes(1)))
    func anUnreadableCatalogPausesWritesUntilRestored() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        try f.registerVolume()
        try breakCatalogBeyondRepair(f)
        let untouched = try Data(contentsOf: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes {
                try await coordinator.performCatalogEdit { editor in
                    try await editor.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28")
                    try await editor.removeImage(sha256: "aa11", albumName: "Trip", year: "2026", month: "07", day: "28")
                    try await editor.recordB2FileIds([B2FileIdUpdate(sha256: "aa11", albumPath: "2026/07/28/Trip", fileId: "b2")])
                }
            }
        }
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }

        #expect(coordinator.isCatalogUnavailable)
        #expect(coordinator.lastError == SyncCoordinator.catalogUnavailableMessage)
        #expect(try Data(contentsOf: f.catalogURL) == untouched, "catalog.json was overwritten")
        #expect(!FileManager.default.fileExists(atPath: f.volumeURL.appendingPathComponent("catalog.json").path),
                "an empty catalog was pushed to the volume")
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await coordinator.loadCatalogForImport(into: CatalogService()) }
        }

        // Restoring is the way out, and is allowed.
        let backup = try writeBackup(f)
        _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(Catalog.verifyIntegrity(at: f.catalogURL) == .valid)
        let service = CatalogService()
        try await finishes { try await coordinator.loadCatalogForImport(into: service) }
        #expect(await service.currentCatalog().years["2025"] != nil)
    }

    /// An import must not start from an empty catalog when one exists on disk.
    /// The first-ever import (no catalog yet) still starts empty.
    @Test(.timeLimit(.minutes(1)))
    func importsLoadTheExistingCatalogOrStartEmptyOnlyWhenThereIsNone() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let fresh = f.makeCoordinator(catalogReady: false)
        let empty = CatalogService()
        try await finishes { try await fresh.loadCatalogForImport(into: empty) }
        #expect(await empty.currentCatalog().years.isEmpty)

        try f.seedCatalogOnDisk(album: "Trip")
        let service = CatalogService()
        try await finishes { try await fresh.loadCatalogForImport(into: service) }
        #expect(await service.currentCatalog().years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] != nil)
    }

    /// Cancelling an import has to take effect while it is still waiting for
    /// launch, not only once the wait ends.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledImportStopsWhileWaitingForLaunch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        let service = CatalogService()

        let attempt = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await coordinator.loadCatalogForImport(into: service)
        }
        await #expect(throws: CancellationError.self) { try await finishes { try await attempt.value } }
        #expect(await service.currentCatalog().years.isEmpty, "a cancelled import still loaded the catalog")
    }

    /// Every window runs `setup()`, which used to reload the catalog from disk
    /// each time — under imports and deletes already in flight. The launch load
    /// now runs once; later calls only wait for it.
    @Test(.timeLimit(.minutes(1)))
    func theLaunchLoadRunsOnceHoweverOftenItIsRequested() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)

        try await finishes {
            async let first: Void = coordinator.loadCatalogAtLaunch()
            async let second: Void = coordinator.loadCatalogAtLaunch()
            _ = await (first, second)
        }

        // Something else rewrites catalog.json after launch (an import's own
        // service). Another window's launch call must not reload it into the
        // shared catalog.
        try f.seedCatalogOnDisk(album: "Other")
        try await finishes {
            await coordinator.loadCatalogAtLaunch()
            await coordinator.waitUntilCatalogReady()
        }

        let shared = await f.catalogService.currentCatalog()
        #expect(Set(shared.years["2026"]?.months["07"]?.days["28"]?.albums.keys.map { $0 } ?? []) == ["Trip"])
    }

    /// The restore save goes through the catalog actor, so it cannot interleave
    /// with other catalog saves and leave catalog.json and its checksum sidecar
    /// disagreeing. That ordering holds by construction; this checks the
    /// invariant under contention but is not a reliable reproduction of the old
    /// race (it did not fail against the previous code in local runs).
    @Test(.timeLimit(.minutes(1)))
    func restoreAndCatalogWritesNeverLeaveAChecksumMismatch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        let backup = try writeBackup(f)

        // A restore and a catalog write started together, many times over; after
        // each round catalog.json must still match its checksum sidecar.
        for round in 0..<40 {
            let restore = Task { _ = try? await coordinator.restoreCatalog(from: .file(backup)) }
            let delete = Task {
                _ = try? await coordinator.performCatalogEdit {
                    try await $0.removeAlbum(name: "Gone\(round)", year: "2026", month: "07", day: "28")
                }
            }
            try await finishes {
                await restore.value
                await delete.value
            }
            let status = Catalog.verifyIntegrity(at: f.catalogURL)
            #expect(status == .valid, "round \(round): catalog and checksum disagree (\(status))")
            if status != .valid { break }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aReadyCoordinatorDoesNotWait() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let coordinator = f.makeCoordinator()
        #expect(coordinator.isCatalogReady)
        try await finishes { await coordinator.waitUntilCatalogReady() }
        try await finishes { try await coordinator.waitUntilCatalogReadyOrCancelled() }
    }

    // MARK: - Launch notices

    @Test(.timeLimit(.minutes(1)))
    func launchLeavesOneNoticeForTheFirstWindowToTake() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        var damaged = try Data(contentsOf: f.catalogURL)
        damaged[damaged.count / 2] ^= 0xFF
        try damaged.write(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)

        // Launch runs before any window exists; the notice waits for one.
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.pendingCatalogNotice == .repaired)
        #expect(coordinator.takeCatalogNotice() == .repaired)
        // A second window does not show it again.
        #expect(coordinator.takeCatalogNotice() == nil)
    }

    /// A catalog whose checksum matches but which this build cannot decode
    /// reports `.valid` integrity — the old alert keyed on `.corrupt` never
    /// fired, and catalog changes were paused without a word.
    @Test(.timeLimit(.minutes(1)))
    func anUndecodableCatalogWithAMatchingChecksumStillTellsTheUser() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let garbage = Data("{ \"version\": \"from an incompatible build\" }".utf8)
        try garbage.write(to: f.catalogURL)
        try Catalog.sha256Hex(of: garbage).write(to: Catalog.checksumURL(for: f.catalogURL), atomically: true, encoding: .utf8)
        let coordinator = f.makeCoordinator(catalogReady: false)

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.catalogIntegrity == .valid)
        #expect(coordinator.isCatalogUnavailable)
        #expect(coordinator.pendingCatalogNotice == .unavailable)

        // Restoring clears it.
        let backup = try writeBackup(f)
        _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        #expect(coordinator.pendingCatalogNotice == nil)
    }

    /// Checksum mismatch PAR2 cannot fix, but the JSON still decodes: the user is
    /// warned (corrupt), and catalog changes are not paused — there is content.
    @Test(.timeLimit(.minutes(1)))
    func aDecodableButUnrepairableCatalogWarnsWithoutPausing() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        var text = try String(contentsOf: f.catalogURL, encoding: .utf8)
        text = text.replacingOccurrences(of: "one.heic", with: "uno.heic")
        try text.write(to: f.catalogURL, atomically: true, encoding: .utf8)
        for name in try FileManager.default.contentsOfDirectory(atPath: f.root.path)
        where name.hasPrefix("catalog.json.") && name.hasSuffix(".par2") {
            try FileManager.default.removeItem(at: f.root.appendingPathComponent(name))
        }
        let coordinator = f.makeCoordinator(catalogReady: false)

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        guard case .corrupt = coordinator.pendingCatalogNotice else {
            Issue.record("expected a corrupt notice, got \(String(describing: coordinator.pendingCatalogNotice))")
            return
        }
        #expect(!coordinator.isCatalogUnavailable)
        try await finishes { try await coordinator.performCatalogEdit { _ in } }

        // Restored (e.g. from Settings, before any main window took the notice):
        // a window opened afterwards must not warn about the replaced catalog.
        let backup = try writeBackup(f)
        _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        #expect(coordinator.pendingCatalogNotice == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func catalogEditsRunWhenHealthyAndAreRefusedWhilePaused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let healthy = f.makeCoordinator(catalogReady: false)
        try await finishes { try await healthy.performCatalogEdit { _ in } }

        let g = try Fixture()
        defer { g.cleanup() }
        try g.seedCatalogOnDisk(album: "Trip")
        try breakCatalogBeyondRepair(g)
        let paused = g.makeCoordinator(catalogReady: false)
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await paused.performCatalogEdit { _ in } }
        }
    }

    // MARK: - Missing (unreachable) catalog

    /// A catalog that is absent but expected — its checksum sidecar left behind —
    /// is not a fresh install. Treating it as one opened the gate with an empty
    /// catalog, and the next write saved that and pushed it everywhere.
    @Test(.timeLimit(.minutes(1)))
    func aMissingCatalogWithItsSidecarLeftBehindPausesChanges() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        try f.registerVolume()
        try FileManager.default.removeItem(at: f.catalogURL)   // sidecars stay
        let coordinator = f.makeCoordinator(catalogReady: false)

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogUnavailable)
        #expect(coordinator.pendingCatalogNotice == .unavailable)

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes {
                try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28") }
            }
        }
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path), "an empty catalog was saved")
        #expect(!FileManager.default.fileExists(atPath: f.volumeURL.appendingPathComponent("catalog.json").path))
    }

    /// `catalogPath` pointing at a disk that is not mounted: the disk's mount
    /// point under the volumes root is gone at launch.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogOnADiskThatIsNotMountedPausesChanges() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let volumesRoot = f.root.appendingPathComponent("Volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumesRoot, withIntermediateDirectories: true)
        let unmounted = volumesRoot.appendingPathComponent("Archive/LumiVault/catalog.json")
        let coordinator = SyncCoordinator(
            catalogService: f.catalogService,
            backupService: f.backupService,
            settingsSyncService: SettingsSyncService(
                syncURL: f.root.appendingPathComponent("settings.json"), defaultsSuiteName: f.suiteName
            ),
            catalogURL: unmounted,
            defaults: f.defaults,
            catalogReady: false,
            volumesRoot: volumesRoot
        )
        coordinator.modelContainer = f.container

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogUnavailable)
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await coordinator.loadCatalogForImport(into: CatalogService()) }
        }

        // Restoring now would create the folder where the disk mounts and work
        // against that copy from then on. Refused until the disk is back.
        let backup = try writeBackup(f)
        await #expect(throws: SyncCoordinator.CatalogDiskNotConnectedError.self) {
            _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        }
        #expect(coordinator.isCatalogUnavailable)
        #expect(!FileManager.default.fileExists(atPath: volumesRoot.appendingPathComponent("Archive").path),
                "a stand-in folder was created at the disk's mount point")
    }

    /// A user-chosen catalog location whose folder does not exist yet — on a
    /// mounted disk — is a new setup, not an unreachable catalog. It must not
    /// pause; the first save creates the folder, as it always has.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogFolderThatDoesNotExistYetIsANewSetupNotAMissingCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let volumesRoot = f.root.appendingPathComponent("Volumes", isDirectory: true)
        let fresh = f.root.appendingPathComponent("Archive/LumiVault/catalog.json")
        let coordinator = SyncCoordinator(
            catalogService: f.catalogService,
            backupService: f.backupService,
            settingsSyncService: SettingsSyncService(
                syncURL: f.root.appendingPathComponent("settings.json"), defaultsSuiteName: f.suiteName
            ),
            catalogURL: fresh,
            defaults: f.defaults,
            catalogReady: false,
            volumesRoot: volumesRoot
        )
        coordinator.modelContainer = f.container

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(coordinator.pendingCatalogNotice == nil)

        let service = CatalogService()
        try await finishes { try await coordinator.loadCatalogForImport(into: service) }
        await service.addImage(CatalogImage(filename: "a.heic", sha256: "a1", sizeBytes: 1, par2Filename: ""),
                               toAlbum: "First", year: "2026", month: "07", day: "28")
        try await service.save(to: fresh)
        #expect(try albums(at: fresh) == ["First"])
    }

    /// The disk goes away after launch. Deletes, imports and pushes must stop
    /// rather than write the in-memory catalog somewhere it does not belong.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogThatDisappearsAfterLaunchBlocksWrites() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        try f.registerVolume()
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(!coordinator.isCatalogPaused)

        try FileManager.default.removeItem(at: f.catalogURL)   // "ejected"; sidecars stay
        // Launch set nothing, but views that offer catalog changes (the Photos
        // picker, which refreshes when it opens) must still see the pause.
        #expect(!coordinator.isCatalogUnavailable)
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused)

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await coordinator.performCatalogEdit { _ in } }
        }
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await coordinator.loadCatalogForImport(into: CatalogService()) }
        }
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes {
                try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28") }
            }
        }
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
        #expect(!FileManager.default.fileExists(atPath: f.volumeURL.appendingPathComponent("catalog.json").path))
    }

    /// The catalog folder is moved or deleted while the app runs — catalog.json
    /// and every sidecar gone, on the boot disk. Having seen the catalog this
    /// session, that is not a first import: starting from empty saved a catalog of
    /// just the new files, and the push copied it over every volume and B2 backup.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogThatVanishesWithItsSidecarsMidSessionIsNotAFirstImport() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        try f.registerVolume()
        let onVolume = f.volumeURL.appendingPathComponent("catalog.json")
        try catalog(albums: ["Trip": "aa11", "Older": "ol00"]).save(to: onVolume)
        let volumeBefore = try Data(contentsOf: onVolume)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        for name in try FileManager.default.contentsOfDirectory(atPath: f.root.path) where name.hasPrefix("catalog.json") {
            try FileManager.default.removeItem(at: f.root.appendingPathComponent(name))
        }

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes { try await coordinator.loadCatalogForImport(into: CatalogService()) }
        }
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }
        #expect(try Data(contentsOf: onVolume) == volumeBefore, "the volume backup was overwritten")
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
    }

    /// macOS can leave an empty mount-point folder behind after an unclean eject
    /// (and mount the disk as "<name> 1"). An existing folder is therefore not a
    /// mounted disk — only a volume root is. A symlink to one (as
    /// "/Volumes/Macintosh HD" is to "/") is resolved and counts as mounted.
    @Test func onlyAVolumeRootCountsAsAMountedDisk() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-volumes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stale = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Boot"), withDestinationURL: URL(fileURLWithPath: "/")
        )

        func catalog(on disk: String) -> URL { root.appendingPathComponent("\(disk)/LumiVault/catalog.json") }
        #expect(SyncCoordinator.isOnUnmountedVolume(catalog(on: "Archive"), volumesRoot: root),
                "a leftover empty mount-point folder counted as a mounted disk")
        #expect(SyncCoordinator.isOnUnmountedVolume(catalog(on: "Gone"), volumesRoot: root))
        #expect(!SyncCoordinator.isOnUnmountedVolume(catalog(on: "Boot"), volumesRoot: root))
        #expect(!SyncCoordinator.isOnUnmountedVolume(URL(fileURLWithPath: "/Users/x/catalog.json"), volumesRoot: root))
    }

    /// A delete started while launch is still loading the catalog reports that it
    /// is waiting (the sheet then offers Cancel), and cancelling it touches nothing.
    @Test(.timeLimit(.minutes(1)))
    func anEditWaitingForLaunchReportsItAndCanBeCancelled() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)

        let waited = CompletionFlag()
        let bodyRan = CompletionFlag()
        let edit = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }   // the sheet's Cancel
            try await coordinator.performCatalogEdit(onWait: { waited.value = true }) { _ in
                bodyRan.value = true
            }
        }
        await #expect(throws: CancellationError.self) { try await finishes { try await edit.value } }
        #expect(waited.value, "waiting for launch was not reported")
        #expect(!bodyRan.value)
    }

    /// Fresh install — no catalog, no sidecar, folder present — still starts empty.
    @Test(.timeLimit(.minutes(1)))
    func aFreshInstallIsNotMistakenForAMissingCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(coordinator.pendingCatalogNotice == nil)
        try await finishes { try await coordinator.performCatalogEdit { _ in } }
    }

    // MARK: - Catalog gone mid-operation

    /// Remove catalog.json and its sidecars — its folder deleted or moved.
    private func removeCatalogFiles(at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
        where name.hasPrefix(url.lastPathComponent) {
            try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// A delete or heal changes files first and edits the catalog last. If the
    /// catalog vanished in between, the edit's save used to create it again at
    /// the old path holding only this session's view (which the next push then
    /// copied over every backup), or fail with the error swallowed. It must throw,
    /// leave nothing at the old path, and pause catalog changes.
    @Test(.timeLimit(.minutes(1)))
    func anEditAfterTheCatalogVanishesThrowsAndDoesNotRecreateIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        await #expect(throws: SyncCoordinator.CatalogGoneError.self) {
            try await finishes {
                try await coordinator.performCatalogEdit { editor in
                    try self.removeCatalogFiles(at: f.catalogURL)   // gone while files were deleted
                    try await editor.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28")
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path), "the edit recreated the vanished catalog")
        #expect(coordinator.isCatalogPaused)

        // The refused edit is still in memory, so the disk coming back (a remount)
        // must not resume changes from that copy: paused until restore or relaunch.
        try f.seedCatalogOnDisk()
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused, "a remount lifted the pause over a stale shared catalog")
    }

    /// The failure a delete flow reports once its files are gone.
    @Test func aFailedCatalogEditIsDescribedNotThrown() async {
        struct DiskFull: LocalizedError { var errorDescription: String? { "The disk is full." } }
        #expect(await SyncCoordinator.catalogNotUpdated { } == nil)
        let message = await SyncCoordinator.catalogNotUpdated { throw DiskFull() }
        #expect(message == "The files were deleted, but catalog.json was not updated. The disk is full.")
        let repeatable = await SyncCoordinator.catalogNotUpdated(then: "Try again.") { throw DiskFull() }
        #expect(repeatable == "The files were deleted, but catalog.json was not updated. The disk is full. Try again.")
    }

    /// An edit whose save fails leaves the shared catalog as it is on disk. Left
    /// holding the unsaved removal, it disagreed with catalog.json, and callers
    /// that dropped the records saw the entry come back on the next reload. With
    /// both left matching the file, the delete can simply be repeated.
    @Test(.timeLimit(.minutes(1)))
    func aFailedEditSaveLeavesTheSharedCatalogMatchingDisk() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        // A folder the save cannot write into (the atomic write needs a temp file there).
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.path) }
        await #expect(throws: (any Error).self) {
            try await coordinator.performCatalogEdit {
                try await $0.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28")
            }
        }

        let shared = await f.catalogService.currentCatalog()
        #expect(shared.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] != nil,
                "the shared catalog kept a removal catalog.json does not have")
        #expect(try albumsOnDisk(f) == ["Trip": ["aa11"]])
    }

    /// An import saves through `saveCatalog(from:)`. A first import creates
    /// catalog.json; if it then vanishes before the import's next save, that save
    /// must be refused too — not treated as another first import.
    @Test(.timeLimit(.minutes(1)))
    func anImportSaveDoesNotRecreateACatalogThatVanished() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(!coordinator.isCatalogPaused)   // a fresh install

        let importService = CatalogService()
        await importService.addImage(
            CatalogImage(filename: "new.heic", sha256: "nn00", sizeBytes: 1, par2Filename: ""),
            toAlbum: "New", year: "2026", month: "07", day: "28"
        )
        try await coordinator.saveCatalog(from: importService)      // creates it
        #expect(try albumsOnDisk(f) == ["New": ["nn00"]])

        try removeCatalogFiles(at: f.catalogURL)
        await #expect(throws: SyncCoordinator.CatalogGoneError.self) {
            try await coordinator.saveCatalog(from: importService)
        }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
        #expect(coordinator.isCatalogPaused)
    }

    // MARK: - Catalog deleted between launches

    /// The catalog folder was deleted while the app was quit. That looked exactly
    /// like a fresh install: launch went on from an empty catalog, and the first
    /// import saved one holding only its own files, which the push then copied
    /// over every backup. The catalog having been seen at that path before must
    /// pause launch instead.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogDeletedWhileQuitPausesTheNextLaunch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let first = f.makeCoordinator(catalogReady: false)
        try await finishes { await first.loadCatalogAtLaunch() }
        #expect(!first.isCatalogPaused)
        #expect(try f.container.mainContext.fetchCount(FetchDescriptor<ImageRecord>()) == 1)

        try removeCatalogFiles(at: f.catalogURL)
        let relaunched = f.makeCoordinator(catalogReady: false, catalogService: CatalogService())
        try await finishes { await relaunched.loadCatalogAtLaunch() }

        #expect(relaunched.isCatalogPaused)
        #expect(relaunched.takeCatalogNotice() == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await relaunched.loadCatalogForImport(into: CatalogService())
        }
    }

    /// A test process — unit tests hosted in the app by `xcodebuild test`, or a UI
    /// test — works on a temporary library but the app's real defaults domain. It
    /// must not record that temporary path as where the catalog lives: that
    /// replaced the real marker, and a real catalog deleted while the app was quit
    /// then read as a fresh install again.
    @Test func aTestProcessDoesNotRememberWhereItsCatalogWas() {
        #expect(!SyncCoordinator.remembersCatalogInThisProcess)
    }

    /// The way out with no backup to restore: rebuild catalog.json from this
    /// Mac's library, which still lists what the lost catalog did. Clears the
    /// pause; the rebuilt catalog holds the albums, not nothing.
    @Test(.timeLimit(.minutes(1)))
    func rebuildingFromTheLibraryEndsAPauseForAMissingCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let first = f.makeCoordinator(catalogReady: false)
        try await finishes { await first.loadCatalogAtLaunch() }   // hydrates the library
        try removeCatalogFiles(at: f.catalogURL)
        let relaunched = f.makeCoordinator(catalogReady: false, catalogService: CatalogService())
        try await finishes { await relaunched.loadCatalogAtLaunch() }
        #expect(relaunched.canRebuildCatalog)

        _ = try await finishes { try await relaunched.rebuildCatalogFromLibrary() }

        #expect(!relaunched.isCatalogPaused)
        #expect(!relaunched.canRebuildCatalog)
        #expect(try albumsOnDisk(f) == ["Trip": ["aa11"]])
        #expect(try f.container.mainContext.fetchCount(FetchDescriptor<ImageRecord>()) == 1)
    }

    /// An empty library — its store reset at the same time catalog.json went
    /// missing — would rebuild an empty catalog, which the next push copies over
    /// every backup. Refused; nothing is written.
    @Test(.timeLimit(.minutes(1)))
    func anEmptyLibraryIsNotRebuiltIntoAnEmptyCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(f.catalogURL.path, forKey: SyncCoordinator.catalogSeenAtPathKey)  // seen before, now gone
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.canRebuildCatalog)

        await #expect(throws: SyncCoordinator.NothingToRebuildError.self) {
            _ = try await finishes { try await coordinator.rebuildCatalogFromLibrary() }
        }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
        #expect(coordinator.isCatalogPaused)
    }

    /// Albums left with no photos (deleting an album's last photo keeps its
    /// record) are not written into a rebuilt catalog, and a library holding only
    /// such albums is as empty as one holding nothing.
    @Test(.timeLimit(.minutes(1)))
    func emptyAlbumsAreLeftOutOfARebuildAndDoNotCountAsContent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(f.catalogURL.path, forKey: SyncCoordinator.catalogSeenAtPathKey)
        let context = f.container.mainContext
        context.insert(AlbumRecord(name: "Emptied", year: "2026", month: "07", day: "28"))
        try context.save()
        #expect(SyncCoordinator.catalogFromLibrary(context).years.isEmpty)

        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        await #expect(throws: SyncCoordinator.NothingToRebuildError.self) {
            try await finishes { try await coordinator.rebuildCatalogFromLibrary() }
        }
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
    }

    /// The way out when the catalog is missing and the library has nothing to
    /// rebuild it from: start over as a first install would. Forgets the marker
    /// and the sidecars left behind (both kept the catalog "expected"), leaves
    /// the pause, writes no catalog — and a later relaunch is not paused again.
    @Test(.timeLimit(.minutes(1)))
    func startingFreshEndsThePauseWhenTheLibraryIsEmpty() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(f.catalogURL.path, forKey: SyncCoordinator.catalogSeenAtPathKey)
        try Data("stale".utf8).write(to: Catalog.checksumURL(for: f.catalogURL))
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogPaused)
        #expect(coordinator.libraryIsEmpty)
        // What an empty library may still hold: an album with no photos. It does
        // not outlive the fresh start.
        let context = f.container.mainContext
        context.insert(AlbumRecord(name: "Emptied", year: "2026", month: "07", day: "28"))
        try context.save()
        // A loaded catalog that lists photos (gone missing mid-session) holds the
        // only copy of their entries: no fresh start over it.
        await f.catalogService.addImage(
            CatalogImage(filename: "old.heic", sha256: "ol00", sizeBytes: 1, par2Filename: ""),
            toAlbum: "Old", year: "2026", month: "07", day: "28"
        )
        await #expect(throws: SyncCoordinator.LoadedCatalogNotEmptyError.self) {
            try await finishes { try await coordinator.startFreshWithoutCatalog() }
        }
        // Only deletion markers left (everything deleted before it went missing):
        // not the new start's content either, so it is cleared.
        await f.catalogService.removeAlbum(name: "Old", year: "2026", month: "07", day: "28")

        #expect(try await finishes { try await coordinator.startFreshWithoutCatalog() })

        let left = await f.catalogService.currentCatalog()
        #expect(left.years.isEmpty && left.deletions == nil, "the old catalog would be saved as the new one")
        #expect(try context.fetchCount(FetchDescriptor<ImageRecord>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<AlbumRecord>()) == 0)
        #expect(!coordinator.isCatalogPaused)
        #expect(f.defaults.string(forKey: SyncCoordinator.catalogSeenAtPathKey) == nil)
        #expect(!FileManager.default.fileExists(atPath: Catalog.checksumURL(for: f.catalogURL).path))
        #expect(!FileManager.default.fileExists(atPath: f.catalogURL.path))
        let relaunched = f.makeCoordinator(catalogReady: false, catalogService: CatalogService())
        try await finishes { await relaunched.loadCatalogAtLaunch() }
        #expect(!relaunched.isCatalogPaused)
    }

    /// Photos that lost their album memberships (the documented failed migration
    /// drops every one, records intact) are never "nothing": any record may hold
    /// the only copy of an encryption nonce, even one with no stored location or
    /// B2 id (a store rebuilt from a catalog has no locations). A rebuild keeps
    /// every one — under the album its stored path names, or else under a
    /// recovery album dated by its import — and the library is empty only with
    /// no records at all.
    @Test func everyAlbumLessPhotoIsRebuiltAndNoneCountsAsEmpty() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let coordinator = f.makeCoordinator()
        let context = f.container.mainContext
        #expect(coordinator.libraryIsEmpty)

        let bare = ImageRecord(sha256: "or00", filename: "orphan.heic", sizeBytes: 1)
        bare.isEncrypted = true
        bare.encryptionNonce = Data(repeating: 7, count: 12)
        bare.addedAt = Date(timeIntervalSince1970: 1_785_196_800)   // 2026-07-28 UTC
        let stored = ImageRecord(sha256: "st00", filename: "kept.heic", sizeBytes: 1)
        stored.storageLocations = [StorageLocation(volumeID: "vol", relativePath: "2026/07/28/Trip/kept.heic")]
        context.insert(bare); context.insert(stored)
        try context.save()
        #expect(!coordinator.libraryIsEmpty)

        let day = SyncCoordinator.catalogFromLibrary(context).years["2026"]?.months["07"]?.days["28"]
        #expect(day?.albums["Trip"]?.images.map(\.sha256) == ["st00"])
        let recovered = day?.albums[SyncCoordinator.recoveredAlbumName]?.images.first
        #expect(recovered?.sha256 == "or00")
        #expect(recovered?.encryptionNonce == Data(repeating: 7, count: 12).base64EncodedString())
    }

    /// Leftover checksum files that cannot be removed keep the catalog "expected",
    /// and so changes paused. Starting fresh says so rather than report success.
    @Test(.timeLimit(.minutes(1)))
    func startingFreshReportsSidecarsItCannotRemove() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(f.catalogURL.path, forKey: SyncCoordinator.catalogSeenAtPathKey)
        try Data("stale".utf8).write(to: Catalog.checksumURL(for: f.catalogURL))
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root.path) }

        await f.catalogService.addImage(
            CatalogImage(filename: "old.heic", sha256: "ol00", sizeBytes: 1, par2Filename: ""),
            toAlbum: "Old", year: "2026", month: "07", day: "28"
        )
        await f.catalogService.removeAlbum(name: "Old", year: "2026", month: "07", day: "28")

        await #expect(throws: SyncCoordinator.StartFreshIncompleteError.self) {
            try await finishes { try await coordinator.startFreshWithoutCatalog() }
        }
        // Nothing else was reset: a half reset let a catalog.json that came back be
        // overwritten by the next sync from an empty start.
        #expect(coordinator.isCatalogPaused)
        #expect(f.defaults.string(forKey: SyncCoordinator.catalogSeenAtPathKey) == f.catalogURL.path)
        #expect(await f.catalogService.currentCatalog().deletions != nil)
    }

    /// A test process runs against a temporary library in the real defaults
    /// domain. Starting fresh there must not clear the marker that protects the
    /// real catalog: only a marker naming this catalog's path is removed.
    @Test(.timeLimit(.minutes(1)))
    func startingFreshLeavesAnotherCatalogsMarkerAlone() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set("/Users/someone/Pictures/LumiVault/catalog.json", forKey: SyncCoordinator.catalogSeenAtPathKey)
        try Data("stale".utf8).write(to: Catalog.checksumURL(for: f.catalogURL))   // paused by this
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogPaused)

        #expect(try await finishes { try await coordinator.startFreshWithoutCatalog() })
        #expect(f.defaults.string(forKey: SyncCoordinator.catalogSeenAtPathKey) == "/Users/someone/Pictures/LumiVault/catalog.json")
    }

    /// Paused over a stale shared catalog (a refused save), with catalog.json back
    /// after a remount: rebuilding is not offered — it would only be refused.
    @Test(.timeLimit(.minutes(1)))
    func aRebuildIsNotOfferedOnceCatalogJsonIsBack() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        _ = try? await coordinator.performCatalogEdit { editor in
            try self.removeCatalogFiles(at: f.catalogURL)
            try await editor.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28")
        }
        #expect(coordinator.canRebuildCatalog)

        try f.seedCatalogOnDisk()
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused)
        #expect(!coordinator.canRebuildCatalog)
    }

    /// Starting fresh would throw away what the library still lists: refused
    /// when it holds photos (rebuild instead), and when catalog.json is back.
    @Test(.timeLimit(.minutes(1)))
    func startingFreshIsRefusedWithPhotosInTheLibraryOrTheCatalogBack() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        let first = f.makeCoordinator(catalogReady: false)
        try await finishes { await first.loadCatalogAtLaunch() }      // hydrates one photo
        try removeCatalogFiles(at: f.catalogURL)
        let relaunched = f.makeCoordinator(catalogReady: false, catalogService: CatalogService())
        try await finishes { await relaunched.loadCatalogAtLaunch() }

        await #expect(throws: SyncCoordinator.LibraryNotEmptyError.self) {
            try await finishes { try await relaunched.startFreshWithoutCatalog() }
        }
        #expect(relaunched.isCatalogPaused)
        #expect(f.defaults.string(forKey: SyncCoordinator.catalogSeenAtPathKey) == f.catalogURL.path)

        try f.seedCatalogOnDisk()                                       // back before a rebuild
        await #expect(throws: SyncCoordinator.CatalogReturnedError.self) {
            try await finishes { try await relaunched.rebuildCatalogFromLibrary() }
        }
    }

    /// A catalog that went missing mid-session is still loaded, deletion markers
    /// and all. The rebuild keeps the markers for what the library no longer
    /// holds, so a merge with another Mac's copy cannot bring back what this Mac
    /// deleted. A rebuild that finds the catalog back reports it did nothing.
    @Test(.timeLimit(.minutes(1)))
    func aRebuildKeepsDeletionMarkersForWhatTheLibraryNoLongerHolds() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try catalog(albums: ["Trip": "aa11", "Old": "oo00"]).save(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }   // hydrates both albums

        // Delete Old: the catalog records a marker, the library drops the records.
        try await coordinator.performCatalogEdit {
            try await $0.removeAlbum(name: "Old", year: "2026", month: "07", day: "28")
        }
        let context = f.container.mainContext
        for album in try context.fetch(FetchDescriptor<AlbumRecord>()) where album.name == "Old" {
            for image in album.images { context.delete(image) }
            context.delete(album)
        }
        // A heal records a new B2 id (stamped), in the catalog and then the library.
        try await coordinator.performCatalogEdit {
            try await $0.recordB2FileIds([B2FileIdUpdate(sha256: "aa11", albumPath: "2026/07/28/Trip", fileId: "b2-healed")])
        }
        for image in try context.fetch(FetchDescriptor<ImageRecord>()) where image.sha256 == "aa11" {
            image.b2FileId = "b2-healed"
        }
        try context.save()

        try removeCatalogFiles(at: f.catalogURL)       // gone mid-session
        coordinator.refreshCatalogPaused()
        #expect(coordinator.canRebuildCatalog)
        #expect(try await finishes { try await coordinator.rebuildCatalogFromLibrary() })

        let rebuilt = try Catalog.load(from: f.catalogURL)
        #expect(try albumsOnDisk(f) == ["Trip": ["aa11"]])
        #expect(rebuilt.deletions?.map(\.album) == ["Old"])
        // The heal's stamp survives, so the new id beats iCloud's unstamped copy.
        let trip = rebuilt.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images.first
        #expect(trip?.b2FileId == "b2-healed")
        #expect(trip?.updatedAt != nil, "the rebuild dropped the heal's stamp")

        // Already back: nothing to rebuild.
        #expect(try await finishes { try await coordinator.rebuildCatalogFromLibrary() } == false)
    }

    /// Only markers for items the catalog does not hold survive: one for an item
    /// it lists would contradict it.
    @Test func onlyDeletionMarkersForAbsentItemsAreKept() {
        let catalog = catalog(albums: ["Trip": "aa11"])
        let marker = { (album: String, sha: String?) in
            CatalogTombstone(year: "2026", month: "07", day: "28", album: album, sha256: sha, deletedAt: .now)
        }
        let kept = SyncCoordinator.tombstones(
            [marker("Trip", nil), marker("Trip", "aa11"), marker("Trip", "zz99"), marker("Gone", nil)],
            absentFrom: catalog
        )
        #expect(kept?.map { "\($0.album)/\($0.sha256 ?? "*")" } == ["Trip/zz99", "Gone/*"])
        #expect(SyncCoordinator.tombstones([marker("Trip", nil)], absentFrom: catalog) == nil)
    }

    /// A catalog rebuilt from the library is the catalog hydration read it from:
    /// every field the library keeps comes back unchanged. (A photo's own date is
    /// not one: the library keeps one date per photo, which hydration takes from
    /// its album, so that is what a rebuilt entry carries. Nor is another album's
    /// B2 id: the library keeps its primary album's — here "Also", first by name —
    /// so only that entry gets it back.)
    @Test func aCatalogRebuiltFromTheLibraryMatchesTheOneItWasHydratedFrom() throws {
        let container = try ModelContainer(
            for: ImageRecord.self, AlbumRecord.self, VolumeRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let added = Date(timeIntervalSince1970: 1_700_000_000)
        let plain = CatalogImage(filename: "a.heic", sha256: "aa11", sizeBytes: 10, par2Filename: "a.par2",
                                 b2FileId: "4_za", addedAt: added)
        let encrypted = CatalogImage(filename: "b.mov", sha256: "bb22", sizeBytes: 20, par2Filename: "b.par2",
                                     encryptionAlgorithm: "AES-256-GCM", encryptionKeyId: "key-1",
                                     encryptionNonce: Data(repeating: 7, count: 12).base64EncodedString(),
                                     addedAt: added, mediaType: "video", durationSeconds: 3.5)
        let original = Catalog(version: 1, lastUpdated: added, years: [
            "2026": CatalogYear(months: ["07": CatalogMonth(days: ["28": CatalogDay(albums: [
                "Trip": CatalogAlbum(addedAt: added, images: [plain, encrypted]),
                "Also": CatalogAlbum(addedAt: added, images: [plain]),
            ])])]),
            "2025": CatalogYear(months: ["01": CatalogMonth(days: ["02": CatalogDay(albums: [
                "Old": CatalogAlbum(addedAt: added, images: [encrypted]),
            ])])]),
        ])
        SyncCoordinator.hydrate(catalog: original, into: container.mainContext)

        var rebuilt = SyncCoordinator.catalogFromLibrary(container.mainContext)
        rebuilt.lastUpdated = original.lastUpdated
        var expected = original
        var tripPlain = plain
        tripPlain.b2FileId = nil
        expected.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] =
            CatalogAlbum(addedAt: added, images: [tripPlain, encrypted])
        #expect(rebuilt == expected)
    }

    /// Over a catalog that exists but cannot be decoded, a rebuild would throw
    /// away what a repair or a newer build might read. Restore is the way out.
    @Test(.timeLimit(.minutes(1)))
    func theCatalogIsNotRebuiltOverAnUnreadableOne() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        try breakCatalogBeyondRepair(f)
        let untouched = try Data(contentsOf: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogPaused)
        #expect(!coordinator.canRebuildCatalog)

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            _ = try await finishes { try await coordinator.rebuildCatalogFromLibrary() }
        }
        #expect(try Data(contentsOf: f.catalogURL) == untouched)
        #expect(coordinator.isCatalogPaused)

        // Deleted after launch: now it is simply missing, and rebuilding applies.
        try removeCatalogFiles(at: f.catalogURL)
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused)
        #expect(coordinator.canRebuildCatalog, "a deleted undecodable catalog still blocked the way out")
    }

    /// A restore decides whether it is leaving the paused state — and so whether
    /// to catch iCloud up — once it holds the session. Read before its wait, it
    /// missed a catalog that vanished while it waited, and iCloud never caught up.
    @Test(.timeLimit(.minutes(1)))
    func aRestoreReadsThePausedStateAfterItsWait() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(!coordinator.isCatalogPaused)

        let holder = holdSession(coordinator)
        for await _ in holder.started { break }
        let backup = try writeBackup(f)
        let restore = Task { @MainActor in try await coordinator.restoreCatalog(from: .file(backup)) }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }
        try removeCatalogFiles(at: localURL)
        holder.release.yield()
        try await finishes { try await holder.task.value }
        _ = try await finishes { try await restore.value }

        // Leaving the (now) paused state catches iCloud up with the restored catalog.
        try await eventually { coordinator.syncStatus == .synced }
        #expect(try albums(at: remoteURL) == ["Restored", "Trip"])
    }

    /// Two records for one album slot are combined into the rebuilt catalog, not
    /// one dropped from a catalog that goes on to every backup.
    @Test func duplicateAlbumRecordsAreCombinedInARebuild() throws {
        let container = try ModelContainer(
            for: ImageRecord.self, AlbumRecord.self, VolumeRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let first = AlbumRecord(name: "Trip", year: "2026", month: "07", day: "28")
        let second = AlbumRecord(name: "Trip", year: "2026", month: "07", day: "28")
        context.insert(first); context.insert(second)
        context.insert(ImageRecord(sha256: "aa11", filename: "a.heic", sizeBytes: 1, albums: [first]))
        context.insert(ImageRecord(sha256: "bb22", filename: "b.heic", sizeBytes: 1, albums: [second]))
        try context.save()

        let images = SyncCoordinator.catalogFromLibrary(context)
            .years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images.map(\.sha256) ?? []
        #expect(Set(images) == ["aa11", "bb22"])
    }

    /// An ordinary restore — not leaving a pause — is a rollback. The next push
    /// must not merge iCloud's catalog back in and undo it: only leaving a pause
    /// makes the first push merge again.
    @Test(.timeLimit(.minutes(1)))
    func anOrdinaryRestoreIsNotMergedUndoneByTheNextPush() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11", "BadImport": "bb22"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "BadImport": "bb22"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        try await finishes { await coordinator.performSync() }
        #expect(!coordinator.isCatalogPaused)

        let backup = f.root.appendingPathComponent("before-bad-import.json")
        try catalog(albums: ["Trip": "aa11"]).save(to: backup)
        _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try albums(at: remoteURL) == ["Trip"], "the push merged the rolled-back album back in")
    }

    /// Several new B2 fileIds are recorded with one save; ids that did not change
    /// do not touch the catalog's date (which would read as a change to sync).
    @Test(.timeLimit(.minutes(1)))
    func b2FileIdsAreRecordedInOneEditAndUnchangedIdsAreNoOps() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try catalog(albums: ["A": "aa11", "B": "bb22"]).save(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        try await coordinator.performCatalogEdit {
            try await $0.recordB2FileIds([
                B2FileIdUpdate(sha256: "aa11", albumPath: "2026/07/28/A", fileId: "id-a"),
                B2FileIdUpdate(sha256: "bb22", albumPath: "2026/07/28/B", fileId: "id-b"),
                B2FileIdUpdate(sha256: "zz99", albumPath: "2026/07/28/Z", fileId: "id-z"),
            ])
        }
        let saved = try Catalog.load(from: f.catalogURL)
        let ids = saved.years.values.flatMap { $0.months.values.flatMap { $0.days.values.flatMap {
            $0.albums.values.flatMap { $0.images.map { ($0.sha256, $0.b2FileId) } } } } }
        #expect(Dictionary(uniqueKeysWithValues: ids) == ["aa11": "id-a", "bb22": "id-b"])

        let before = await f.catalogService.currentCatalog().lastUpdated
        await f.catalogService.recordB2FileIds([B2FileIdUpdate(sha256: "aa11", albumPath: "2026/07/28/A", fileId: "id-a")])
        #expect(await f.catalogService.currentCatalog().lastUpdated == before)
    }

    // MARK: - Restore out of the paused state

    /// While paused, syncs were refused (the launch sync left an error status).
    /// A restore that ends the paused state clears that and catches iCloud up —
    /// a merge, so nothing is lost there. It must NOT copy the restored catalog
    /// over the volume and B2 backups: the restore may be older than them, and
    /// they are the user's other ways back.
    @Test(.timeLimit(.minutes(1)))
    func restoringOutOfThePausedStateCatchesUpICloudButKeepsBackups() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.registerVolume()
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try Data("{ not a catalog".utf8).write(to: localURL)
        try catalog(albums: ["Y": "yy00"]).save(to: remoteURL)
        // A newer backup on the volume than the one about to be restored.
        let onVolume = f.volumeURL.appendingPathComponent("catalog.json")
        try catalog(albums: ["Newer": "nw00"]).save(to: onVolume)
        let volumeBefore = try Data(contentsOf: onVolume)

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogUnavailable)
        try await finishes { await coordinator.performSync() }   // the refused launch sync
        #expect(coordinator.syncStatus == .error)

        let backup = try writeBackup(f)
        _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(coordinator.syncStatus != .error)

        // iCloud catches up in the background, merging rather than overwriting.
        try await eventually { coordinator.syncStatus == .synced }
        #expect(try albums(at: remoteURL) == ["Restored", "Y"])
        #expect(try albums(at: localURL) == ["Restored", "Y"])
        // The volume's newer backup is untouched.
        #expect(try Data(contentsOf: onVolume) == volumeBefore)
    }

    /// The launch sync queues for the catalog session behind whatever got there
    /// first. A delete that did pushed this Mac's catalog straight over iCloud's,
    /// dropping albums other Macs added while this one was off. The first push of
    /// a launch merges instead.
    @Test(.timeLimit(.minutes(1)))
    func theFirstPushOfALaunchMergesICloudInsteadOfOverwritingIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try albums(at: remoteURL) == ["Trip", "FromOtherMac"])
        #expect(try albums(at: localURL) == ["Trip", "FromOtherMac"])
    }

    /// iCloud's catalog cannot be decoded. A push that only merged would leave it
    /// that way for good (nothing to merge, so nothing written); as a plain push
    /// always did, the first push replaces it with this Mac's catalog.
    @Test(.timeLimit(.minutes(1)))
    func theFirstPushReplacesAnUnreadableICloudCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try Data("{ not a catalog".utf8).write(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try albums(at: remoteURL) == ["Trip"])
    }

    /// A sync that loses the catalog mid-way has merged into memory (and iCloud)
    /// what never reached disk or the library. The disk coming back must not
    /// resume changes from that copy: paused until restore or relaunch.
    @Test(.timeLimit(.minutes(1)))
    func aSyncThatLosesTheCatalogStaysPausedAfterARemount() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let dir = f.root.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let remoteURL = dir.appendingPathComponent("remote-catalog.json")
        let localURL = dir.appendingPathComponent("local-catalog.json")
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        let service = SyncService(catalogService: f.catalogService, syncURL: remoteURL)
        let coordinator = SyncCoordinator(
            catalogService: f.catalogService, backupService: f.backupService,
            settingsSyncService: SettingsSyncService(
                syncURL: f.root.appendingPathComponent("settings.json"), defaultsSuiteName: f.suiteName
            ),
            catalogURL: localURL, defaults: f.defaults, syncService: service, catalogReady: false
        )
        coordinator.modelContainer = f.container
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let remove = { [self] in try self.removeCatalogFiles(at: localURL) }
        await service.setBeforeLocalSaveForTesting { @MainActor in try? remove() }

        try await finishes { await coordinator.performSync() }
        #expect(coordinator.syncStatus == .error)

        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)   // the disk is back
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused, "a remount lifted the pause over a stale shared catalog")
    }

    /// A coordinator whose first push merges through `service`, with a volume to
    /// distribute to, and iCloud's copy holding an album this Mac lacks.
    private func makeFirstPushCoordinator(_ f: Fixture) throws -> (SyncCoordinator, SyncService, localURL: URL, onVolume: URL) {
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        try f.registerVolume()
        let dir = f.root.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let remoteURL = dir.appendingPathComponent("remote-catalog.json")
        let localURL = dir.appendingPathComponent("local-catalog.json")
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        let service = SyncService(catalogService: f.catalogService, syncURL: remoteURL)
        let coordinator = SyncCoordinator(
            catalogService: f.catalogService, backupService: f.backupService,
            settingsSyncService: SettingsSyncService(
                syncURL: f.root.appendingPathComponent("settings.json"), defaultsSuiteName: f.suiteName
            ),
            catalogURL: localURL, defaults: f.defaults, syncService: service, catalogReady: false
        )
        coordinator.modelContainer = f.container
        return (coordinator, service, localURL, f.volumeURL.appendingPathComponent("catalog.json"))
    }

    /// The catalog vanishes during the merge a launch's first push runs. The merge
    /// is in memory only: nothing may be distributed (it would send the unsaved
    /// copy to every volume and B2), and changes stay paused past a remount.
    @Test(.timeLimit(.minutes(1)))
    func aFirstPushThatLosesTheCatalogDistributesNothingAndStaysPaused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let (coordinator, service, localURL, onVolume) = try makeFirstPushCoordinator(f)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let remove = { [self] in try self.removeCatalogFiles(at: localURL) }
        await service.setBeforeLocalSaveForTesting { @MainActor in try? remove() }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(!FileManager.default.fileExists(atPath: onVolume.path), "the unsaved merge reached a volume")
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)   // the disk is back
        coordinator.refreshCatalogPaused()
        #expect(coordinator.isCatalogPaused)
    }

    /// The first push's merge changed the shared catalog but could not save it.
    /// That copy is not on disk, so it is not distributed this time.
    @Test(.timeLimit(.minutes(1)))
    func aFirstPushWhoseMergeCannotBeSavedDistributesNothing() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let (coordinator, _, localURL, onVolume) = try makeFirstPushCoordinator(f)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let dir = localURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(!FileManager.default.fileExists(atPath: onVolume.path), "a merge that is not on disk reached a volume")
        // Nor does it stay in memory, and the skipped distribution is reported.
        let shared = await f.catalogService.currentCatalog()
        #expect(shared.years["2026"]?.months["07"]?.days["28"]?.albums["FromOtherMac"] == nil,
                "an unwritten merge stayed in the shared catalog")
        #expect(coordinator.lastError != nil)

        // Control: with the save working again, the next push merges, saves and
        // distributes — so the volume staying empty above was the refusal.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try await finishes { await coordinator.pushAfterLocalChange() }
        #expect(try albums(at: onVolume) == ["Trip", "FromOtherMac"])
    }

    /// iCloud's catalog exists but cannot be read. The read used to return nil —
    /// "iCloud has no catalog" — and the sync then seeded iCloud with this Mac's
    /// catalog, overwriting the newer one there. It must fail instead.
    @Test(.timeLimit(.minutes(1)))
    func anUnreadableICloudCatalogIsNotOverwritten() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dir = f.root.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let remoteURL = dir.appendingPathComponent("remote-catalog.json")
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        let remoteBefore = try Data(contentsOf: remoteURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: remoteURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: remoteURL.path) }
        let service = SyncService(catalogService: f.catalogService, syncURL: remoteURL)

        await #expect(throws: (any Error).self) { _ = try await service.sync() }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: remoteURL.path)
        #expect(try Data(contentsOf: remoteURL) == remoteBefore, "iCloud's catalog was overwritten")
    }

    /// A sync's merge changes the shared catalog before it writes iCloud and disk.
    /// When those writes fail, the merge must not stay in memory: kept, the next
    /// edit saved it while the library never got it, and the next sync (seeing
    /// nothing new) never hydrated it.
    @Test(.timeLimit(.minutes(1)))
    func aSyncWhoseMergeCannotBeWrittenDropsItFromMemory() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let dir = localURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        try await finishes { await coordinator.performSync() }

        #expect(coordinator.syncStatus == .error)
        let shared = await f.catalogService.currentCatalog()
        #expect(shared.years["2026"]?.months["07"]?.days["28"]?.albums["FromOtherMac"] == nil,
                "an unwritten merge stayed in the shared catalog")
    }

    /// A new Mac may not see iCloud's catalog yet (read as "no remote file").
    /// Seeding iCloud with its empty catalog then replaced the real one; with
    /// nothing local, there is nothing to seed.
    @Test(.timeLimit(.minutes(1)))
    func anEmptyLocalCatalogDoesNotSeedICloud() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let remoteURL = f.root.appendingPathComponent("remote-catalog.json")
        let service = SyncService(catalogService: f.catalogService, syncURL: remoteURL)

        #expect(try await service.sync() == false)
        #expect(!FileManager.default.fileExists(atPath: remoteURL.path), "an empty catalog was written to iCloud")

        // With something local, seeding still happens.
        await f.catalogService.addImage(
            CatalogImage(filename: "a.heic", sha256: "aa11", sizeBytes: 1, par2Filename: ""),
            toAlbum: "Trip", year: "2026", month: "07", day: "28"
        )
        _ = try await service.sync()
        #expect(try albums(at: remoteURL) == ["Trip"])
    }

    /// A new Mac's launch sync finds nothing — an empty catalog, and iCloud's not
    /// delivered yet. That merged nothing, so the first push must still merge:
    /// marked merged, it overwrote iCloud's catalog once that arrived.
    @Test(.timeLimit(.minutes(1)))
    func aLaunchSyncThatSawNothingLeavesTheFirstPushMerging() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        try await finishes { await coordinator.performSync() }        // sees nothing
        #expect(!FileManager.default.fileExists(atPath: remoteURL.path))

        try catalog(albums: ["FromOtherMac": "om00"]).save(to: remoteURL)   // arrives
        await f.catalogService.addImage(
            CatalogImage(filename: "n.heic", sha256: "nn00", sizeBytes: 1, par2Filename: ""),
            toAlbum: "New", year: "2026", month: "07", day: "28"
        )
        try await f.catalogService.save(to: localURL)                  // an import
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }

        #expect(try albums(at: remoteURL) == ["FromOtherMac", "New"], "the push overwrote iCloud's catalog")
    }

    /// iCloud's catalog is valid JSON this build cannot decode — written by a newer
    /// version, not damaged. The first push must leave it alone rather than
    /// replace the newer Mac's catalog with this one's older view.
    @Test(.timeLimit(.minutes(1)))
    func theFirstPushLeavesANewerFormatICloudCatalogAlone() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        let newer = Data(#"{"version": 99, "format": "from the future"}"#.utf8)
        try newer.write(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try Data(contentsOf: remoteURL) == newer, "a newer-format catalog was overwritten")
        #expect(coordinator.lastError == SyncService.SyncError.remoteCatalogUnsupported.localizedDescription)
    }

    /// A sync merged iCloud, then a newer version wrote iCloud's catalog. The next
    /// sync fails on it; the push after must merge again (and so leave it alone),
    /// not plain-push this Mac's older view over it.
    @Test(.timeLimit(.minutes(1)))
    func aSyncThatMeetsANewerFormatMakesTheNextPushMergeAgain() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        try await finishes { await coordinator.performSync() }        // merges: seeds iCloud
        #expect(try albums(at: remoteURL) == ["Trip"])

        let newer = Data(#"{"version": 99, "format": "from the future"}"#.utf8)
        try newer.write(to: remoteURL)
        try await finishes { await coordinator.performSync() }        // fails on it
        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try Data(contentsOf: remoteURL) == newer, "the push overwrote a newer-format catalog")
    }

    /// Valid JSON that fails to decode is "newer" only when it says so (a format
    /// version above this build's). Otherwise it is damaged — and the first push
    /// replaces it, rather than every sync blaming a newer version that does not
    /// exist while this Mac's changes never reach iCloud.
    @Test(.timeLimit(.minutes(1)))
    func validButBrokenICloudJSONIsTreatedAsDamaged() async throws {
        #expect(SyncService.isNewerCatalogFormat(Data(#"{"version": 2}"#.utf8)))
        #expect(!SyncService.isNewerCatalogFormat(Data(#"{"version": 1, "years": "oops"}"#.utf8)))
        #expect(!SyncService.isNewerCatalogFormat(Data(#"{"years": {}}"#.utf8)))

        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try Data(#"{"version": 1, "years": "oops"}"#.utf8).write(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        try await finishes { await coordinator.pushAfterLocalChange() }

        #expect(try albums(at: remoteURL) == ["Trip"])

        // Restoring from a newer-format iCloud catalog says to update LumiVault,
        // not that the data is in the wrong format.
        try Data(#"{"version": 2}"#.utf8).write(to: remoteURL)
        let service = SyncService(catalogService: CatalogService(), syncURL: remoteURL)
        await #expect(throws: SyncService.SyncError.self) { _ = try await service.readICloudCatalog() }
    }

    /// The catalog vanishes while a sync is reading iCloud (which can wait on a
    /// download). The sync's local save must not recreate it at the old path.
    @Test(.timeLimit(.minutes(1)))
    func aSyncDoesNotRecreateACatalogThatVanishesMidSync() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let dir = f.root.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let remoteURL = dir.appendingPathComponent("remote-catalog.json")
        let localURL = dir.appendingPathComponent("local-catalog.json")
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "FromOtherMac": "om00"]).save(to: remoteURL)
        try await f.catalogService.load(from: localURL)
        let service = SyncService(catalogService: f.catalogService, syncURL: remoteURL)
        let remove = { [self] in try self.removeCatalogFiles(at: localURL) }
        await service.setBeforeLocalSaveForTesting { @MainActor in try? remove() }

        await #expect(throws: SyncService.SyncError.self) { _ = try await service.sync() }
        #expect(!FileManager.default.fileExists(atPath: localURL.path), "the sync recreated the vanished catalog")
    }

    // MARK: - Sync requests

    /// A sync requested while one is running — after it has already pulled — is
    /// not dropped: one more run follows and picks up what changed meanwhile.
    @Test(.timeLimit(.minutes(1)))
    func aSyncRequestedDuringARunningSyncRunsOnceMoreAfterIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        var hookRuns = 0
        coordinator.afterSyncPassForTesting = { @MainActor in
            hookRuns += 1
            guard hookRuns == 1 else { return }
            // Another Mac pushes album Z after this sync pulled; its metadata
            // callback asks for a sync while this one is still running.
            try? catalog(albums: ["Trip": "aa11", "Z": "zz00"]).save(to: remoteURL)
            await coordinator.performSync()
        }
        try await finishes { await coordinator.performSync() }

        #expect(hookRuns == 2, "the request made during the run did not get its own run")
        #expect(try albums(at: localURL) == ["Trip", "Z"])
    }

    /// `onWait` lets a sheet say it is waiting — only when it actually is.
    @Test(.timeLimit(.minutes(1)))
    func importsReportWaitingOnlyWhenAnotherSessionHoldsTheCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let freeWait = CompletionFlag()
        try await finishes {
            try await coordinator.performCatalogImport(into: CatalogService(), onWait: { freeWait.value = true }) {}
        }
        #expect(!freeWait.value, "reported waiting with the catalog free")

        let holder = startPausedImport(coordinator)
        for await _ in holder.loaded { break }
        let busyWait = CompletionFlag()
        let second = Task { @MainActor in
            try await coordinator.performCatalogImport(into: CatalogService(), onWait: { busyWait.value = true }) {}
        }
        try await eventually { busyWait.value }
        holder.proceed.yield()
        try await finishes { try await holder.task.value }
        try await finishes { try await second.value }
    }

    // MARK: - Catalog sessions

    /// A coordinator whose sync service merges with a "remote" catalog in a temp
    /// directory. The test SyncService saves the merge to `local-catalog.json`
    /// beside its target, so that file is this coordinator's catalog.
    private func makeSyncingCoordinator(_ f: Fixture) throws -> (SyncCoordinator, localURL: URL, remoteURL: URL) {
        let dir = f.root.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let remoteURL = dir.appendingPathComponent("remote-catalog.json")
        let localURL = dir.appendingPathComponent("local-catalog.json")
        let coordinator = SyncCoordinator(
            catalogService: f.catalogService,
            backupService: f.backupService,
            settingsSyncService: SettingsSyncService(
                syncURL: f.root.appendingPathComponent("settings.json"),
                defaultsSuiteName: f.suiteName
            ),
            catalogURL: localURL,
            defaults: f.defaults,
            syncService: SyncService(catalogService: f.catalogService, syncURL: remoteURL),
            catalogReady: false
        )
        coordinator.modelContainer = f.container
        return (coordinator, localURL, remoteURL)
    }

    /// A catalog that went missing mid-session is still loaded when the library
    /// is rebuilt. The library keeps no update stamps, so a rebuilt entry dated by
    /// its record lost every merge to iCloud's older copy: a heal's new B2 id, not
    /// yet pushed, came back as the dead one. The rebuild carries each entry's
    /// version from the loaded catalog — and where the two differ, takes the loaded
    /// entry: a merge or edit whose save found the catalog gone is in memory only,
    /// never in the library. Stamped as newer, the library's copy undid it.
    @Test func aRebuildKeepsTheLoadedCatalogsVersions() {
        let addedAt = Date(timeIntervalSince1970: 1_750_000_000)   // in the past: a stamp of now must beat it
        let healedAt = addedAt.addingTimeInterval(3600)
        func image(_ id: String, added: Date, updated: Date? = nil) -> CatalogImage {
            var image = CatalogImage(filename: "a.heic", sha256: "aa11", sizeBytes: 1, par2Filename: "", b2FileId: id)
            image.addedAt = added
            image.updatedAt = updated
            return image
        }
        func catalog(_ image: CatalogImage) -> Catalog {
            Catalog(version: 1, lastUpdated: .now, years: ["2026": CatalogYear(months: ["07": CatalogMonth(
                days: ["28": CatalogDay(albums: ["Trip": CatalogAlbum(addedAt: addedAt, images: [image])])]
            )])])
        }
        func entry(_ c: Catalog) -> CatalogImage? { c.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images.first }
        let iCloud = image("b2-dead", added: addedAt)                                    // not yet pushed to
        let loaded = catalog(image("b2-healed", added: addedAt, updated: healedAt))
        let rebuiltFromLibrary = catalog(image("b2-healed", added: addedAt.addingTimeInterval(-60)))

        let carried = SyncCoordinator.carryingVersions(from: loaded, into: rebuiltFromLibrary)
        #expect(entry(carried)?.addedAt == addedAt)
        #expect(entry(carried)?.updatedAt == healedAt)
        #expect(entry(carried).map { $0.reconciled(with: iCloud).b2FileId } == "b2-healed", "the merge brought back the dead id")

        // The loaded catalog ahead of the library — another Mac's heal merged in
        // memory only: its entry, not the library's dead id restamped.
        let behind = SyncCoordinator.carryingVersions(from: loaded, into: catalog(image("b2-dead", added: addedAt)))
        #expect(entry(behind) == entry(loaded))
        #expect(entry(behind).map { $0.reconciled(with: iCloud).b2FileId } == "b2-healed")
        // A re-import, encrypted, merged in memory only: taken whole, nonce and all.
        var reimport = image("b2-enc", added: addedAt.addingTimeInterval(7200))
        reimport.encryptionAlgorithm = "AES-256-GCM"
        reimport.encryptionNonce = "bm9uY2Vub25jZQ=="
        let reimported = SyncCoordinator.carryingVersions(from: catalog(reimport), into: catalog(image("b2-dead", added: addedAt)))
        #expect(entry(reimported) == reimport)
        // Same id, different encryption: still the loaded entry, never a mix.
        var sameId = reimport
        sameId.b2FileId = "b2-dead"
        #expect(entry(SyncCoordinator.carryingVersions(from: catalog(sameId), into: catalog(image("b2-dead", added: addedAt)))) == sameId)
        // Not in the loaded catalog (relaunched since): left as the library dates it.
        #expect(entry(SyncCoordinator.carryingVersions(from: Catalog(version: 1, lastUpdated: .now, years: [:]), into: rebuiltFromLibrary)) == entry(rebuiltFromLibrary))
    }

    /// A photo in two albums, its library id the deleted album's: after the delete
    /// it takes the remaining album's, not the deleted (dead) file's.
    @Test(.timeLimit(.minutes(1)))
    func aPhotoLeftInAnotherAlbumTakesThatAlbumsB2FileId() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let image = { (id: String) in
            CatalogImage(filename: "a.heic", sha256: "aa11", sizeBytes: 1, par2Filename: "", b2FileId: id)
        }
        try Catalog(version: 1, lastUpdated: .now, years: ["2026": CatalogYear(months: ["07": CatalogMonth(days: ["28": CatalogDay(albums: [
            "Beach": CatalogAlbum(addedAt: .now, images: [image("beach-id")]),
            "Trip": CatalogAlbum(addedAt: .now, images: [image("trip-id")]),
        ])])])]).save(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let context = f.container.mainContext
        let record = try #require(try context.fetch(FetchDescriptor<ImageRecord>()).first)
        #expect(record.b2FileId == "beach-id")   // Beach: primary, first by name

        let beach = try #require(record.albums.first { $0.name == "Beach" })
        try await coordinator.performCatalogEdit { editor in
            try await editor.removeAlbum(name: "Beach", year: "2026", month: "07", day: "28")
            _ = record.removeFromAlbum(beach, context: context)
            context.delete(beach)
            await editor.refreshLibraryB2FileIds(of: [record])
        }
        #expect(record.b2FileId == "trip-id", "kept the deleted album's file")
    }

    private func catalog(albums: [String: String]) -> Catalog {
        var entries: [String: CatalogAlbum] = [:]
        for (name, sha) in albums {
            entries[name] = CatalogAlbum(addedAt: .now, images: [
                CatalogImage(filename: "\(sha).heic", sha256: sha, sizeBytes: 1, par2Filename: "")
            ])
        }
        return Catalog(version: 1, lastUpdated: .now, years: ["2026": CatalogYear(months: ["07": CatalogMonth(
            days: ["28": CatalogDay(albums: entries)]
        )])])
    }

    private func albums(at url: URL) throws -> Set<String> {
        let c = try Catalog.load(from: url)
        return Set(c.years.values.flatMap { $0.months.values.flatMap { $0.days.values.flatMap { $0.albums.keys } } })
    }

    /// Runs an import session that pauses after loading, until the test lets it
    /// add album "New" and save — the window another flow could slip into.
    private struct PausedImport {
        let task: Task<Void, Error>
        let loaded: AsyncStream<Void>
        let proceed: AsyncStream<Void>.Continuation
    }

    private func startPausedImport(_ coordinator: SyncCoordinator) -> PausedImport {
        let (loaded, loadedContinuation) = AsyncStream<Void>.makeStream()
        let (proceed, proceedContinuation) = AsyncStream<Void>.makeStream()
        let importService = CatalogService()
        let url = coordinator.catalogURL
        let task = Task { @MainActor in
            try await coordinator.performCatalogImport(into: importService) {
                loadedContinuation.yield()
                for await _ in proceed { break }
                await importService.addImage(
                    CatalogImage(filename: "new.heic", sha256: "nn00", sizeBytes: 1, par2Filename: ""),
                    toAlbum: "New", year: "2026", month: "07", day: "28"
                )
                try await importService.save(to: url)
            }
        }
        return PausedImport(task: task, loaded: loaded, proceed: proceedContinuation)
    }

    /// Review scenario: another Mac added album Y. A launch sync merges it while
    /// an import that loaded the catalog before the merge is still running; the
    /// import's save then dropped Y. The sync now waits for the import's session
    /// and merges into what the import saved.
    @Test(.timeLimit(.minutes(1)))
    func aSyncDuringAnImportWaitsAndKeepsBothChanges() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "Y": "yy00"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let paused = startPausedImport(coordinator)
        for await _ in paused.loaded { break }

        let sync = Task { @MainActor in await coordinator.performSync() }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        paused.proceed.yield()
        try await finishes { try await paused.task.value }
        try await finishes { await sync.value }

        #expect(try albums(at: localURL) == ["Trip", "New", "Y"])
    }

    /// A restore issued while an import is running applies after it, instead of
    /// being overwritten by the import's later save.
    @Test(.timeLimit(.minutes(1)))
    func aRestoreDuringAnImportIsNotOverwrittenByIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let backup = try writeBackup(f)

        let paused = startPausedImport(coordinator)
        for await _ in paused.loaded { break }
        let restore = Task { @MainActor in try await coordinator.restoreCatalog(from: .file(backup)) }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        paused.proceed.yield()
        try await finishes { try await paused.task.value }
        _ = try await finishes { try await restore.value }

        #expect(try albums(at: f.catalogURL) == ["Restored"])
    }

    /// A delete's catalog update issued during an import used to be saved from
    /// the shared catalog and then overwritten by the import's save. It now runs
    /// after the import, on the catalog the import saved.
    @Test(.timeLimit(.minutes(1)))
    func aDeleteDuringAnImportKeepsBothTheImportAndTheDelete() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try catalog(albums: ["Trip": "aa11", "Old": "oo00"]).save(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let paused = startPausedImport(coordinator)
        for await _ in paused.loaded { break }
        let delete = Task { @MainActor in
            try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Old", year: "2026", month: "07", day: "28") }
        }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        paused.proceed.yield()
        try await finishes { try await paused.task.value }
        try await finishes { try await delete.value }

        #expect(try albums(at: f.catalogURL) == ["Trip", "New"])
    }

    /// A push reloads the shared catalog from disk. Unsessioned, that reload could
    /// land between a sync's merge and its save (or a delete's edit and its save),
    /// and the save then wrote the stale disk copy back. It now waits its turn.
    @Test(.timeLimit(.minutes(1)))
    func aPushThatReloadsFromDiskWaitsForTheCatalogSession() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let holder = startPausedImport(coordinator)
        for await _ in holder.loaded { break }
        let finished = CompletionFlag()
        let push = Task { @MainActor in
            await coordinator.pushAfterLocalChange(reloadFromDisk: true)
            finished.value = true
        }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        #expect(!finished.value, "the push reloaded the catalog while another session held it")

        holder.proceed.yield()
        try await finishes { try await holder.task.value }
        try await finishes { await push.value }
        #expect(finished.value)
        // Its reload ran after the import's save, so the shared catalog has New.
        let shared = await f.catalogService.currentCatalog()
        #expect(shared.years["2026"]?.months["07"]?.days["28"]?.albums["New"] != nil)
    }

    /// A sync waiting behind an import neither shows "syncing" while it waits nor
    /// runs if the user turned iCloud sync off meanwhile.
    @Test(.timeLimit(.minutes(1)))
    func aSyncWaitingBehindAnImportHonoursSyncBeingTurnedOff() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11"]).save(to: remoteURL)
        let remoteBefore = try Data(contentsOf: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let holder = startPausedImport(coordinator)
        for await _ in holder.loaded { break }
        let sync = Task { @MainActor in await coordinator.performSync() }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        #expect(coordinator.syncStatus != .syncing, "showed syncing while only waiting for the session")

        f.defaults.set(false, forKey: "iCloudSyncEnabled")   // the user turns sync off
        holder.proceed.yield()
        try await finishes { try await holder.task.value }
        try await finishes { await sync.value }

        #expect(try Data(contentsOf: remoteURL) == remoteBefore, "synced to iCloud after sync was turned off")
        #expect(coordinator.syncStatus != .synced)
    }

    /// A delete or heal holds the catalog session from before its first file
    /// operation until the catalog records it — it cannot delete files and then
    /// leave the catalog update waiting behind an import.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogEditStartsOnlyOnceItHoldsTheSessionAndRecordsItsChange() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try catalog(albums: ["Trip": "aa11", "Old": "oo00"]).save(to: f.catalogURL)
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let holder = startPausedImport(coordinator)
        for await _ in holder.loaded { break }
        let bodyStarted = CompletionFlag()
        let edit = Task { @MainActor in
            try await coordinator.performCatalogEdit { editor in
                bodyStarted.value = true          // "files deleted" from here on
                try await editor.removeAlbum(name: "Old", year: "2026", month: "07", day: "28")
            }
        }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        #expect(!bodyStarted.value, "the edit began deleting while an import held the catalog")

        holder.proceed.yield()
        try await finishes { try await holder.task.value }
        try await finishes { try await edit.value }
        #expect(bodyStarted.value)
        #expect(try albums(at: f.catalogURL) == ["Trip", "New"])
    }

    /// With catalog changes paused, an edit is refused before its body runs —
    /// no file is touched.
    @Test(.timeLimit(.minutes(1)))
    func aCatalogEditIsRefusedBeforeItsBodyWhileChangesArePaused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        try breakCatalogBeyondRepair(f)
        let coordinator = f.makeCoordinator(catalogReady: false)
        let bodyRan = CompletionFlag()

        await #expect(throws: SyncCoordinator.CatalogUnavailableError.self) {
            try await finishes {
                try await coordinator.performCatalogEdit { _ in bodyRan.value = true }
            }
        }
        #expect(!bodyRan.value)
    }

    /// Holds the catalog session with an edit whose body waits until released —
    /// a session holder that writes nothing itself.
    private func holdSession(_ coordinator: SyncCoordinator) -> (task: Task<Void, Error>, started: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            try await coordinator.performCatalogEdit { _ in
                startedContinuation.yield()
                for await _ in release { break }
            }
        }
        return (task, started, releaseContinuation)
    }

    /// The catalog vanishes while a sync waits for the session. Once it runs, the
    /// sync must not merge and save — that would recreate catalog.json at the old
    /// path, a copy that diverges from the real one.
    @Test(.timeLimit(.minutes(1)))
    func aSyncWaitingWhileTheCatalogVanishesDoesNotRecreateIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try catalog(albums: ["Trip": "aa11", "Y": "yy00"]).save(to: remoteURL)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let holder = holdSession(coordinator)
        for await _ in holder.started { break }
        let sync = Task { @MainActor in await coordinator.performSync() }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }

        let dir = localURL.deletingLastPathComponent()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasPrefix("local-catalog.json") {
            try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        holder.release.yield()
        try await finishes { try await holder.task.value }
        try await finishes { await sync.value }

        #expect(!FileManager.default.fileExists(atPath: localURL.path), "the sync recreated the vanished catalog")
        #expect(coordinator.syncStatus == .error)
        #expect(coordinator.isCatalogPaused, "views offering changes were not told")
    }

    /// Paused because catalog.json was missing at launch; then its disk comes
    /// back and the catalog is readable again. "Restore from Backup…" must not
    /// replace that current catalog with an older backup.
    @Test(.timeLimit(.minutes(1)))
    func aRestoreAfterTheCatalogIsReachableAgainIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let current = try Data(contentsOf: f.catalogURL)
        try FileManager.default.moveItem(at: f.catalogURL, to: f.root.appendingPathComponent("away.json"))
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogUnavailable)

        // The disk is reconnected.
        try FileManager.default.moveItem(at: f.root.appendingPathComponent("away.json"), to: f.catalogURL)
        let backup = try writeBackup(f)
        await #expect(throws: SyncCoordinator.CatalogReachableAgainError.self) {
            _ = try await finishes { try await coordinator.restoreCatalog(from: .file(backup)) }
        }
        #expect(try Data(contentsOf: f.catalogURL) == current)
    }

    /// Two quick pushes (delete A, delete B) whose distribution finishes out of
    /// order must not leave a volume with the older snapshot.
    @Test(.timeLimit(.minutes(1)))
    func anOlderPushNeverOverwritesANewerOneOnTheVolumes() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try catalog(albums: ["Trip": "aa11", "Old": "oo00"]).save(to: f.catalogURL)
        try f.registerVolume()
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        // Hold the first push's distribution until the second has distributed.
        // The hook runs after the snapshot, so "snapshotted" means push 1 holds
        // the catalog with Old in it.
        let (snapshotted, snapshottedContinuation) = AsyncStream<Void>.makeStream()
        let (secondDone, secondDoneContinuation) = AsyncStream<Void>.makeStream()
        coordinator.beforeDistributionForTesting = { generation in
            if generation == 1 {
                snapshottedContinuation.yield()
                for await _ in secondDone { break }
            }
        }
        let first = Task { @MainActor in await coordinator.pushAfterLocalChange(reloadFromDisk: false) }
        for await _ in snapshotted { break }

        try await finishes {
            try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Old", year: "2026", month: "07", day: "28") }
        }
        try await finishes { await coordinator.pushAfterLocalChange(reloadFromDisk: false) }
        secondDoneContinuation.yield()
        try await finishes { await first.value }

        let onVolume = f.volumeURL.appendingPathComponent("catalog.json")
        #expect(try albums(at: onVolume) == ["Trip"], "the older snapshot (with Old) reached the volume last")
    }

    /// An iCloud-only user whose local catalog went missing: syncing is refused
    /// while it is missing (an empty local catalog must not seed iCloud), so
    /// restoring from iCloud's copy is the way back.
    @Test(.timeLimit(.minutes(1)))
    func restoringFromICloudRecoversAMissingCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        let (coordinator, localURL, remoteURL) = try makeSyncingCoordinator(f)
        try catalog(albums: ["Trip": "aa11"]).save(to: localURL)
        try FileManager.default.removeItem(at: localURL)            // sidecars stay: "missing"
        try catalog(albums: ["Trip": "aa11", "Y": "yy00"]).save(to: remoteURL)

        try await finishes { await coordinator.loadCatalogAtLaunch() }
        #expect(coordinator.isCatalogUnavailable)

        _ = try await finishes { try await coordinator.restoreCatalog(from: .iCloud) }
        #expect(!coordinator.isCatalogUnavailable)
        #expect(try albums(at: localURL) == ["Trip", "Y"])
    }

    @Test(.timeLimit(.minutes(1)))
    func restoringFromAnEmptyICloudFailsClearly() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let (coordinator, _, _) = try makeSyncingCoordinator(f)
        await #expect(throws: SyncCoordinator.NoICloudCatalogError.self) {
            _ = try await finishes { try await coordinator.restoreCatalog(from: .iCloud) }
        }
    }

    /// A restore behind an import says it is waiting, like the other flows.
    @Test(.timeLimit(.minutes(1)))
    func aRestoreWaitingBehindAnImportReportsIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }
        let backup = try writeBackup(f)

        let holder = holdSession(coordinator)
        for await _ in holder.started { break }
        let waited = CompletionFlag()
        let restore = Task { @MainActor in
            try await coordinator.restoreCatalog(from: .file(backup), onWait: { waited.value = true })
        }
        try await eventually { waited.value }
        holder.release.yield()
        try await finishes { try await holder.task.value }
        _ = try await finishes { try await restore.value }
        #expect(try albumsOnDisk(f) == ["Restored": ["cc33"]])
    }

    /// The heal views skip the catalog session entirely when nothing is healable.
    @Test func onlyMissingReplicasAreHealable() {
        func d(_ kind: DiscrepancyKind) -> Discrepancy { Discrepancy(sha256: "s", filename: "f", kind: kind) }
        #expect(ReconciliationService.isHealable(d(.danglingLocation(volumeID: "v"))))
        #expect(ReconciliationService.isHealable(d(.danglingB2FileId)))
        #expect(ReconciliationService.isHealable(d(.staleB2FileId(currentFileId: "live", recordedFileId: "dead"))))
        #expect(!ReconciliationService.isHealable(d(.orphanOnVolume(volumeID: "v", path: "p"))))
        #expect(!ReconciliationService.isHealable(d(.orphanInB2(fileId: "i", fileName: "n"))))
        #expect(!ReconciliationService.isHealable(d(.missingFromVolume(volumeID: "v"))))
        #expect(!ReconciliationService.isHealable(d(.hashMismatch(volumeID: "v", expected: "a", actual: "b"))))
    }

    /// Waiting for another session is cancellable, like waiting for launch.
    @Test(.timeLimit(.minutes(1)))
    func anImportCancelledWhileWaitingForAnotherSessionStops() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Trip")
        let coordinator = f.makeCoordinator(catalogReady: false)
        try await finishes { await coordinator.loadCatalogAtLaunch() }

        let holder = startPausedImport(coordinator)
        for await _ in holder.loaded { break }

        let waiter = Task { @MainActor in
            try await coordinator.performCatalogImport(into: CatalogService()) {}
        }
        try await eventually { coordinator.catalogSessionQueueLength >= 1 }   // queued behind the import
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await finishes { try await waiter.value } }

        holder.proceed.yield()
        try await finishes { try await holder.task.value }
    }

    // MARK: - pushAfterLocalChange

    @Test func pushDistributesTheCatalogToEveryRegisteredVolume() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        try f.registerVolume()

        await f.makeCoordinator().pushAfterLocalChange()

        // The whole point of the push: every external volume gets a copy of
        // catalog.json, so any one of them can restore the archive on its own.
        let onVolume = f.volumeURL.appendingPathComponent("catalog.json")
        #expect(FileManager.default.fileExists(atPath: onVolume.path),
                "catalog was not distributed to the registered volume")

        let distributed = try Catalog.load(from: onVolume)
        #expect(distributed.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] != nil)
    }

    @Test func pushReloadsFromDiskByDefaultSoExternalMutationsAreNotLost() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.registerVolume()

        // The in-memory service starts empty; disk has an album written by some
        // other CatalogService instance (the deletion flows do exactly this).
        try f.seedCatalogOnDisk(album: "WrittenElsewhere")

        await f.makeCoordinator().pushAfterLocalChange(reloadFromDisk: true)

        let distributed = try Catalog.load(from: f.volumeURL.appendingPathComponent("catalog.json"))
        #expect(distributed.years["2026"]?.months["07"]?.days["28"]?.albums["WrittenElsewhere"] != nil,
                "reloadFromDisk did not pick up the on-disk catalog")
    }

    @Test func pushWithoutReloadDistributesTheInMemoryCatalogInstead() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.registerVolume()
        try f.seedCatalogOnDisk(album: "OnDiskOnly")

        // Callers that already mutated the catalog in memory pass false, so a
        // silently-failed save cannot resurrect deleted content from disk.
        await f.catalogService.addImage(
            CatalogImage(filename: "x.heic", sha256: "bb22", sizeBytes: 1, par2Filename: ""),
            toAlbum: "InMemoryOnly", year: "2026", month: "07", day: "28"
        )
        await f.makeCoordinator().pushAfterLocalChange(reloadFromDisk: false)

        let day = try Catalog.load(from: f.volumeURL.appendingPathComponent("catalog.json"))
            .years["2026"]?.months["07"]?.days["28"]
        #expect(day?.albums["InMemoryOnly"] != nil)
        #expect(day?.albums["OnDiskOnly"] == nil, "reloadFromDisk: false still read from disk")
    }

    /// iCloud switched on, but no `SyncService` wired up — the volume backup must
    /// still happen and the push must not hang or throw.
    ///
    /// This replaces a test that set nothing and asserted only that the volume file
    /// existed. The fixture builds a fresh UUID-scoped defaults suite, so
    /// `iCloudSyncEnabled` and `b2Enabled` were already absent; its `removeObject`
    /// calls removed keys that never existed and it could not fail unless
    /// `pushDistributesTheCatalogToEveryRegisteredVolume` failed too. Setting the flag
    /// to `true` is what makes this a distinct path: `pushAfterLocalChange` reads
    /// `if iCloudEnabled, let service = syncService`, so with the key absent the first
    /// condition short-circuits and `syncService` is never evaluated.
    ///
    /// `b2Enabled` is deliberately left off. Turning it on would send the push into
    /// `loadB2Credentials()` → `B2Credentials.load()`, which reads the real login
    /// keychain under a *fixed* account — on a machine with B2 configured this test
    /// would upload a throwaway catalog to the developer's real bucket. Covering that
    /// branch needs a credential-provider seam, not a defaults flag.
    @Test func pushWithICloudEnabledButNoSyncServiceStillDistributesToVolumes() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        try f.registerVolume()

        f.defaults.set(true, forKey: "iCloudSyncEnabled")
        #expect(f.defaults.bool(forKey: "b2Enabled") == false,
                "b2Enabled must stay off — see the note above")

        await f.makeCoordinator().pushAfterLocalChange()

        let onVolume = f.volumeURL.appendingPathComponent("catalog.json")
        #expect(FileManager.default.fileExists(atPath: onVolume.path),
                "an unconfigured iCloud leg stopped the volume backup")
        let distributed = try Catalog.load(from: onVolume)
        #expect(distributed.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] != nil)
    }

    @Test func pushSurvivesAVolumeThatCannotBeWritten() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        try f.registerVolume()

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: f.volumeURL.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: f.volumeURL.path)
        }

        // A read-only drive must not take the app down or abort the push; the
        // error is collected and reported, not thrown.
        await f.makeCoordinator().pushAfterLocalChange()

        // Assert the failure path was actually exercised rather than the write
        // quietly succeeding — otherwise this test passes for the wrong reason.
        #expect(!FileManager.default.fileExists(
            atPath: f.volumeURL.appendingPathComponent("catalog.json").path),
            "the volume was writable after all — this test no longer covers the failure path")

        // And the local catalog is untouched by the volume failure.
        #expect(FileManager.default.fileExists(atPath: f.catalogURL.path))
    }

    // MARK: - restoreCatalog

    @Test func restoreFromFileWritesTheCatalogLocallyAndLoadsIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }

        // A backup sitting somewhere else on disk.
        let backupURL = f.root.appendingPathComponent("backup.json")
        let image = CatalogImage(filename: "r.heic", sha256: "cc33", sizeBytes: 5, par2Filename: "")
        try Catalog(
            version: 1, lastUpdated: .now,
            years: ["2025": CatalogYear(months: ["01": CatalogMonth(
                days: ["02": CatalogDay(albums: ["Restored": CatalogAlbum(addedAt: .now, images: [image])])]
            )])]
        ).save(to: backupURL)

        let restored = try await f.makeCoordinator().restoreCatalog(from: .file(backupURL))

        #expect(restored.years["2025"]?.months["01"]?.days["02"]?.albums["Restored"] != nil)
        // It must also land at the coordinator's catalog path — a restore that
        // only returns a value leaves the app pointing at the old catalog.
        #expect(FileManager.default.fileExists(atPath: f.catalogURL.path))
        let onDisk = try Catalog.load(from: f.catalogURL)
        #expect(onDisk.years["2025"]?.months["01"]?.days["02"]?.albums["Restored"] != nil)
        // And the live service reflects it without a relaunch.
        let live = await f.catalogService.currentCatalog()
        #expect(live.years["2025"]?.months["01"]?.days["02"]?.albums["Restored"] != nil)
    }

    @Test func restoreFromAMissingFileThrowsInsteadOfClobberingTheLocalCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk(album: "Existing")

        await #expect(throws: (any Error).self) {
            _ = try await f.makeCoordinator().restoreCatalog(
                from: .file(f.root.appendingPathComponent("does-not-exist.json"))
            )
        }

        // The pre-existing catalog must survive a failed restore.
        let onDisk = try Catalog.load(from: f.catalogURL)
        #expect(onDisk.years["2026"]?.months["07"]?.days["28"]?.albums["Existing"] != nil)
    }

    // MARK: - Catalog mutation helpers

    @Test func removingAnAlbumMutatesTheCatalogAndPersistsIt() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()

        let coordinator = f.makeCoordinator()
        try await f.catalogService.load(from: f.catalogURL)
        try await coordinator.performCatalogEdit { try await $0.removeAlbum(name: "Trip", year: "2026", month: "07", day: "28") }

        // Persisted, not just mutated in memory.
        let onDisk = try Catalog.load(from: f.catalogURL)
        #expect(onDisk.years["2026"]?.months["07"]?.days["28"]?.albums["Trip"] == nil)
    }

    @Test func updatingAB2FileIdPersistsToTheCatalogOnDisk() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()

        let coordinator = f.makeCoordinator()
        try await f.catalogService.load(from: f.catalogURL)
        try await coordinator.performCatalogEdit {
            try await $0.recordB2FileIds([B2FileIdUpdate(sha256: "aa11", albumPath: "2026/07/28/Trip", fileId: "4_zabc123")])
        }

        let image = try Catalog.load(from: f.catalogURL)
            .years["2026"]?.months["07"]?.days["28"]?.albums["Trip"]?.images.first
        #expect(image?.b2FileId == "4_zabc123")
    }

    // MARK: - Volume resolution

    @Test func volumeSnapshotsResolveOnlyBookmarksThatStillPointSomewhere() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.seedCatalogOnDisk()
        try f.registerVolume(id: "vol-good")

        // A second volume whose bookmark resolves to a directory that is gone —
        // the disconnected-drive case. It must be skipped, not crash the push.
        let ghostDir = f.root.appendingPathComponent("ghost", isDirectory: true)
        try FileManager.default.createDirectory(at: ghostDir, withIntermediateDirectories: true)
        let ghostBookmark = try BookmarkResolver.createBookmark(for: ghostDir)
        try FileManager.default.removeItem(at: ghostDir)
        f.container.mainContext.insert(VolumeRecord(
            volumeID: "vol-ghost", label: "Ghost", mountPoint: ghostDir.path,
            bookmarkData: ghostBookmark
        ))
        try f.container.mainContext.save()

        await f.makeCoordinator().pushAfterLocalChange()

        #expect(FileManager.default.fileExists(
            atPath: f.volumeURL.appendingPathComponent("catalog.json").path),
            "the healthy volume must still receive the catalog")
    }
}

// MARK: - Deadline helper

struct DeadlineExceeded: Error, CustomStringConvertible {
    let seconds: Double
    var description: String { "timed out after \(seconds)s — a wait that should have ended (gate, session, queued operation) never did" }
}

/// Run `operation`, throwing `DeadlineExceeded` if it has not finished in time.
///
/// `.timeLimit` is not enough for the catalog gate: it cancels the test, and a
/// wait that ignores cancellation (a broken gate) then never returns, so the run
/// hangs rather than failing. Here the operation runs in its own task and the
/// caller is resumed by whichever finishes first — a stuck operation is left
/// behind and the test fails.
@MainActor
func finishes<T: Sendable>(
    within seconds: Double = 20,
    _ operation: @escaping @MainActor @Sendable () async throws -> T
) async throws -> T {
    let slot = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: nil)
    return try await withCheckedThrowingContinuation { continuation in
        slot.withLock { $0 = continuation }
        Task { @MainActor in
            do {
                let value = try await operation()
                slot.withLock { $0.take() }?.resume(returning: value)
            } catch {
                slot.withLock { $0.take() }?.resume(throwing: error)
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            slot.withLock { $0.take() }?.resume(throwing: DeadlineExceeded(seconds: seconds))
        }
    }
}

/// Poll `condition` until it holds, throwing `DeadlineExceeded` if it does not
/// within `seconds`. Tests wait on an observable fact (an operation queued for
/// the catalog session) with this, instead of sleeping and hoping it got there.
@MainActor
func eventually(within seconds: Double = 20, _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now >= deadline { throw DeadlineExceeded(seconds: seconds) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Catalog sidecars

@Suite
struct CatalogSidecarFailureTests {
    /// catalog.json is written before its checksum and PAR2 sidecars. A sidecar
    /// failure after that must not report the catalog unsaved (callers kept
    /// records for an edit that was on disk), and must not leave the previous
    /// catalog's sidecars beside it: launch would call it corrupt, and PAR2 could
    /// "repair" it back into the previous one. It loads as "no checksum yet".
    @Test func aSidecarFailureStillSavesAndDropsStaleSidecars() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        let image = CatalogImage(filename: "a.heic", sha256: "aa11", sizeBytes: 1, par2Filename: "")
        let before = Catalog(version: 1, lastUpdated: .now, years: [:])
        try before.save(to: url)
        #expect(FileManager.default.fileExists(atPath: Catalog.par2URL(for: url).path))

        // A checksum path the save cannot write a file to.
        let checksumURL = Catalog.checksumURL(for: url)
        try FileManager.default.removeItem(at: checksumURL)
        try FileManager.default.createDirectory(at: checksumURL, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: checksumURL.appendingPathComponent("blocker"), withIntermediateDirectories: false)

        let after = Catalog(version: 1, lastUpdated: .now, years: ["2026": CatalogYear(months: ["07": CatalogMonth(
            days: ["28": CatalogDay(albums: ["Trip": CatalogAlbum(addedAt: .now, images: [image])])]
        )])])
        try after.save(to: url)

        #expect(try Catalog.load(from: url).years.keys.sorted() == ["2026"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("catalog.json.") && $0.hasSuffix(".par2") }
        #expect(leftovers.isEmpty, "stale PAR2 sidecars left beside the new catalog: \(leftovers)")
        #expect(Catalog.verifyIntegrity(at: url) == .checksumMissing)
    }
}

// MARK: - iCloud download wait

/// Restore from iCloud reads iCloud's catalog straight after asking for it to
/// download. A copy iCloud had evicted is only a `.catalog.json.icloud`
/// placeholder until then, and the read reported "no catalog" for one that was there.
@Suite
struct ICloudDownloadWaitTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumivault-icloudwait-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func aDownloadedFileIsReadAtOnce() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        try Data("{}".utf8).write(to: url)
        #expect(try await SyncService.waitForICloudDownload(of: url, timeout: .seconds(5)))
    }

    @Test func noFileAndNoPlaceholderMeansICloudHasNone() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        #expect(try await SyncService.waitForICloudDownload(of: url, timeout: .seconds(5)) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEvictedCopyIsWaitedForUntilItDownloads() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        let placeholder = SyncService.iCloudPlaceholderURL(for: url)
        #expect(placeholder.lastPathComponent == ".catalog.json.icloud")
        try Data().write(to: placeholder)
        let download = Task {
            try await Task.sleep(for: .milliseconds(200))
            try Data("{}".utf8).write(to: url)
            try FileManager.default.removeItem(at: placeholder)
        }
        #expect(try await SyncService.waitForICloudDownload(of: url, timeout: .seconds(20), pollInterval: .milliseconds(20)))
        try await download.value
    }

    /// The placeholder goes away without a file arriving: iCloud's copy was
    /// deleted. That is "none", not a download to time out on.
    @Test(.timeLimit(.minutes(1)))
    func aPlaceholderThatDisappearsMeansNone() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        let placeholder = SyncService.iCloudPlaceholderURL(for: url)
        try Data().write(to: placeholder)
        let removal = Task {
            try await Task.sleep(for: .milliseconds(100))
            try FileManager.default.removeItem(at: placeholder)
        }
        #expect(try await SyncService.waitForICloudDownload(of: url, timeout: .seconds(20), pollInterval: .milliseconds(20)) == false)
        try await removal.value
    }

    @Test func aDownloadThatNeverFinishesTimesOut() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.json")
        try Data().write(to: SyncService.iCloudPlaceholderURL(for: url))
        await #expect(throws: SyncService.SyncError.self) {
            try await SyncService.waitForICloudDownload(of: url, timeout: .milliseconds(100), pollInterval: .milliseconds(20))
        }
    }
}
