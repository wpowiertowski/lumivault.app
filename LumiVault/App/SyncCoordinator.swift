import Foundation
import SwiftUI
import AppKit
import SwiftData
import os

/// App-level coordinator that owns the shared CatalogService and SyncService,
/// wires iCloud monitoring, and exposes sync state to SwiftUI views.
@Observable
final class SyncCoordinator: @unchecked Sendable {
    private(set) var syncStatus: SyncStatus = .idle
    private(set) var lastSyncedAt: Date?
    private(set) var lastError: String?
    private(set) var isICloudAvailable: Bool = false
    private(set) var catalogIntegrity: Catalog.IntegrityStatus?

    private let catalogService: CatalogService
    private let backupService: CatalogBackupService
    private var syncService: SyncService?
    private let settingsSyncService: SettingsSyncService
    private var isSyncing = false
    /// A sync is waiting for the catalog session. Later requests coalesce into it
    /// instead of queuing a run each (an import can hold the session for hours).
    @ObservationIgnored private var syncQueued = false
    /// A sync was requested while one was running, after it had already pulled.
    /// One more run follows, so a change pushed by another Mac meanwhile is not
    /// left waiting for an unrelated trigger.
    @ObservationIgnored private var syncRequestedDuringRun = false
    /// catalog.json has existed at some point this session (see `catalogIsMissing`).
    @ObservationIgnored private var catalogFileSeen = false
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []
    /// Push snapshots are numbered inside the catalog session, and distributed to
    /// volumes and B2 one push at a time, newest-wins: a push whose snapshot is
    /// older than one already distributed skips, so two quick pushes finishing out
    /// of order cannot leave a volume holding the older catalog.
    @ObservationIgnored private var pushGeneration = 0
    @ObservationIgnored private var distributedGeneration = 0
    @ObservationIgnored private let distributionLock = AsyncSemaphore(count: 1)
    /// iCloud's catalog has been merged in this launch. Until then a push must
    /// merge rather than overwrite: the launch sync queues behind whatever reached
    /// the catalog first, and a delete that got there first pushed this Mac's
    /// catalog over albums other Macs had added while it was off.
    @ObservationIgnored private var mergedICloudThisLaunch = false

    /// Record that a sync merged iCloud's catalog — unless it can have done
    /// nothing: from an empty catalog with no change, iCloud's was not there to
    /// see (a new Mac before iCloud delivered it). Marked merged then, the next
    /// push overwrote iCloud's catalog when it arrived.
    private func noteICloudMerged(from before: Catalog, remoteChanges: Bool) {
        if before.years.isEmpty && (before.deletions ?? []).isEmpty && !remoteChanges { return }
        mergedICloudThisLaunch = true
    }
    /// Test seam: awaited with a push's generation before it distributes.
    @ObservationIgnored var beforeDistributionForTesting: ((Int) async -> Void)?
    /// Test seam: awaited after a sync's pull/merge/save, while it is still running.
    @ObservationIgnored var afterSyncPassForTesting: (() async -> Void)?
    /// Where external disks mount. Injectable so tests can model an unmounted disk.
    private let volumesRoot: URL
    private var settingsPushDebounce: Task<Void, Never>?

    /// True once launch has verified (and, if needed, repaired) catalog.json,
    /// loaded it and hydrated the store. Until then the shared in-memory catalog
    /// is empty and the file on disk may be mid-repair, so anything that loads,
    /// saves or distributes the catalog waits on `waitUntilCatalogReady()`.
    ///
    /// The launch work used to block the main thread, which (by accident) kept the
    /// user from starting an import or a delete before it finished. Now that it
    /// runs off the main thread, the UI is live during it: an import could read a
    /// catalog that was still being repaired, fail to decode it, carry on with an
    /// empty one and save that over catalog.json; a delete could save the shared,
    /// still-empty catalog the same way.
    private(set) var isCatalogReady: Bool
    /// True when launch found a catalog.json it could not read, even after the
    /// PAR2 repair. The in-memory catalog is then empty, and saving it would
    /// replace the user's catalog — and, via push, its copies on volumes, B2 and
    /// iCloud — with nothing. Catalog writes, pushes, syncs and imports are
    /// refused until a restore replaces it.
    private(set) var isCatalogUnavailable = false
    /// catalog.json exists but could not be decoded at launch (as opposed to
    /// missing). Rebuilding it from the library is offered only for a missing one:
    /// over an undecodable file it would discard what a repair or a newer build
    /// could read.
    private(set) var catalogFailedToDecode = false

    /// catalog.json failed to decode at launch and is still there. Once it is
    /// deleted, it is simply missing, and rebuilding or starting fresh applies.
    private var catalogStillUndecodable: Bool {
        catalogFailedToDecode && FileManager.default.fileExists(atPath: catalogURL.path)
    }
    /// The one launch load. Whoever needs the catalog first starts it — the main
    /// window's setup, a Settings action, an import — so the gate opens even
    /// when no main window is ever shown.
    @ObservationIgnored private var launchLoad: Task<Void, Never>?
    /// `setup()` is called from every window's `.task`; this makes the second and
    /// later calls wait for the first instead of reloading the catalog from disk
    /// under imports and deletes that are already in flight.
    @ObservationIgnored private var setupRun: Task<Void, Never>?
    /// Cancellable waiters (imports): resumed when the gate opens, or with
    /// `CancellationError` when their task is cancelled first.
    @ObservationIgnored private var readyWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    /// What launch found about catalog.json that the user must be told, until a
    /// window takes it. Kept here rather than derived in the view from
    /// `catalogIntegrity` changes: launch can finish before any window exists
    /// (it starts in `App.init`), and an `.onChange` attached later never sees
    /// a value set before it.
    private(set) var pendingCatalogNotice: CatalogNotice?

    enum CatalogNotice: Equatable {
        /// Checksum mismatch that PAR2 could not repair; the catalog still decoded.
        case corrupt(expected: String, actual: String)
        /// Checksum mismatch that PAR2 repaired.
        case repaired
        /// catalog.json could not be decoded: catalog changes are paused.
        case unavailable
    }

    /// One whole catalog read-modify-write cycle at a time. Imports and resyncs
    /// load catalog.json into their own `CatalogService` and save it back much
    /// later; a sync merges into the shared one and saves; a restore replaces it.
    /// Interleaved, any of them could save a catalog loaded before another's
    /// save and erase it (a merged remote album, an import, a restore). Each
    /// holds the session for its whole cycle.
    @ObservationIgnored private var sessionHeld = false
    @ObservationIgnored private var sessionQueue: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var defaultsObserver: NSObjectProtocol?
    var modelContainer: ModelContainer?

    /// Where this coordinator reads and writes `catalog.json`, and which defaults
    /// domain it consults. Injected rather than read from `Constants.Paths` /
    /// `UserDefaults.standard` at each use site so a test can drive the real
    /// distribution logic without touching the user's `~/Pictures/LumiVault` —
    /// several of these paths *write* the catalog, so a global default here is a
    /// live hazard, not just an isolation nuisance.
    /// Imports pass this to `PipelinedImportCoordinator`, so an import saves to
    /// the same file `loadCatalogForImport` read it from.
    let catalogURL: URL
    private let defaults: UserDefaults
    /// Whether "catalog.json was seen at this path" is remembered in `defaults`
    /// across launches. Off in any test process — a UI test, or unit tests hosted
    /// in the app by `xcodebuild test` — which runs against a temporary library
    /// but the real defaults domain, and must not write a temp path over the
    /// marker that protects the real catalog.
    private let remembersCatalogAcrossLaunches: Bool
    /// What the production initializer uses: only a process that may resolve the
    /// real library remembers where its catalog was seen.
    nonisolated static var remembersCatalogInThisProcess: Bool {
        Constants.Paths.resolvesProductionLibrary
    }

    enum SyncStatus: Sendable {
        case idle, syncing, synced, error, disabled
    }

    /// Production initializer: the real library catalog and the standard defaults.
    init() {
        self.catalogService = CatalogService()
        self.backupService = CatalogBackupService()
        self.settingsSyncService = SettingsSyncService()
        self.catalogURL = Constants.Paths.resolvedCatalogURL
        self.defaults = .standard
        self.remembersCatalogAcrossLaunches = Self.remembersCatalogInThisProcess
        self.isCatalogReady = false
        self.volumesRoot = URL(fileURLWithPath: "/Volumes", isDirectory: true)
    }

    /// Test initializer. Mirrors `SettingsSyncService.init(syncURL:defaultsSuiteName:)`
    /// and `SyncService`'s test-only init: same code path, no shared global state.
    init(
        catalogService: CatalogService,
        backupService: CatalogBackupService,
        settingsSyncService: SettingsSyncService,
        catalogURL: URL,
        defaults: UserDefaults,
        syncService: SyncService? = nil,
        catalogReady: Bool = true,
        volumesRoot: URL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
    ) {
        self.volumesRoot = volumesRoot
        self.catalogService = catalogService
        self.backupService = backupService
        self.settingsSyncService = settingsSyncService
        self.catalogURL = catalogURL
        self.defaults = defaults
        self.remembersCatalogAcrossLaunches = true   // tests pass their own defaults suite
        self.syncService = syncService
        // Tests that never run launch inject a catalog that is ready to use;
        // pass false to exercise the launch gate (the first waiter starts the load).
        self.isCatalogReady = catalogReady
    }

    // MARK: - Setup

    /// Launch work, run once however many windows call it.
    func setup() async {
        if setupRun == nil {
            setupRun = Task { await self.performSetup() }
        }
        await setupRun?.value
    }

    private func performSetup() async {
        await loadCatalogAtLaunch()

        // Initialize sync service
        let service = SyncService(catalogService: catalogService)
        self.syncService = service

        let available = await service.isICloudAvailable
        self.isICloudAvailable = available

        // If iCloud sync is enabled, pull on launch and start monitoring
        let enabled = defaults.bool(forKey: "iCloudSyncEnabled")

        if enabled && available {
            // Monitoring first, and the launch sync in its own task: the sync waits
            // for the catalog session, and an import started during launch can
            // hold that for its whole run — setup (and the Photos monitor started
            // after it) must not wait with it.
            await startMonitoring()
            Task { await self.performSync() }
        }

        // A disk holding the catalog can come or go at any time; keep the paused
        // state current for views that show it. This tracks a catalog that went
        // missing after launch. A pause launch itself set stays until a restore or
        // a relaunch (the alert says so): the catalog was never loaded.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshCatalogPaused() }
            })
        }

        // Push local preference changes (import defaults, B2, encryption, …) to the
        // synced settings document. Debounced; syncSettings() is a no-op when nothing
        // in the document actually changed, so unrelated defaults writes are cheap.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.settingsPushDebounce?.cancel()
                self.settingsPushDebounce = Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    await self.syncSettings()
                }
            }
        }
    }

    /// `Catalog.verifyIntegrity` on a background thread. Separate from `setup()`
    /// so it can be tested without the iCloud and legacy-migration side effects
    /// `setup()` carries.
    nonisolated static func verifyCatalogIntegrity(at url: URL) async -> Catalog.IntegrityStatus {
        await Task.detached(priority: .userInitiated) {
            Catalog.verifyIntegrity(at: url)
        }.value
    }

    /// Migrate, verify, load and hydrate the local catalog, then open the gate.
    /// Runs once; later calls wait for that run. Split out of `setup()` so it can
    /// be tested without the iCloud lookup `setup()` also performs.
    func loadCatalogAtLaunch() async {
        if isCatalogReady { return }
        if launchLoad == nil {
            launchLoad = Task { await self.performLaunchLoad() }
        }
        await launchLoad?.value
    }

    private func performLaunchLoad() async {
        // The gate opens however this ends, so nothing waits forever.
        defer { markCatalogReady() }
        defer { refreshCatalogPaused() }

        // Move a pre-existing catalog out of the sandbox container into the
        // user-accessible library, one time, before anything reads it. Part of the
        // launch load (not setup) because whoever starts the load must see it.
        migrateLegacyCatalogIfNeeded()

        // Absent but expected (sidecar left behind, or its folder gone — an external
        // disk that is not mounted) is not a fresh install: starting from an empty
        // catalog there is how a later save wiped the real one.
        if catalogIsMissing {
            isCatalogUnavailable = true
            lastError = Self.catalogUnavailableMessage
            pendingCatalogNotice = .unavailable
            Logger(subsystem: "app.lumivault", category: "sync").error(
                "catalog.json is missing from \(self.catalogURL.path, privacy: .public) where one is expected. Catalog writes are paused."
            )
            return
        }

        let exists = FileManager.default.fileExists(atPath: catalogURL.path)

        // Verify catalog integrity before loading — off the main actor:
        // verification reads and hashes the whole catalog (and may run a PAR2
        // repair), which held up the first frames of every launch.
        if exists {
            catalogIntegrity = await Self.verifyCatalogIntegrity(at: catalogURL)
        }
        // Published once, after the load attempt below: set before it, a window
        // could take "corrupt" and show that alert while "unavailable" arrived
        // behind it and never showed.
        var notice: CatalogNotice?
        switch catalogIntegrity {
        case .corrupt(let expected, let actual): notice = .corrupt(expected: expected, actual: actual)
        case .repaired: notice = .repaired
        default: break
        }
        defer { pendingCatalogNotice = notice }

        do {
            if exists { try await catalogService.load(from: catalogURL) }
        } catch {
            // A catalog that exists but cannot be decoded, even after repair.
            // Proceeding with the empty in-memory catalog is what let the first
            // write replace the user's catalog with nothing.
            isCatalogUnavailable = true
            catalogFailedToDecode = true
            lastError = Self.catalogUnavailableMessage
            // Whatever the checksum said: a catalog with a matching or missing
            // sidecar can still fail to decode (e.g. written by an incompatible
            // build), and the user has to learn that changes are paused.
            notice = .unavailable
            Logger(subsystem: "app.lumivault", category: "sync").error(
                "catalog.json exists but could not be read: \(error.localizedDescription, privacy: .public). Catalog writes are paused."
            )
            return
        }

        // Rebuild SwiftData from the catalog on launch when the store looks
        // empty or out of sync with catalog.json (e.g. the container was reset
        // or a prior hydration failed). Ongoing syncs only hydrate on remote
        // changes, so without this a lost store that already agrees with iCloud
        // would never repopulate and the sidebar/grid would stay empty.
        let loaded = await catalogService.currentCatalog()
        hydrateSwiftDataIfStale(catalog: loaded)
    }

    /// Returns once the launch catalog load has finished, starting it if nothing
    /// has yet. Call before loading, saving or distributing catalog.json.
    func waitUntilCatalogReady() async {
        await loadCatalogAtLaunch()
    }

    /// `waitUntilCatalogReady`, but returns early with `CancellationError` when the
    /// calling task is cancelled — so cancelling an import takes effect even while
    /// it is still waiting for launch.
    func waitUntilCatalogReadyOrCancelled() async throws {
        if isCatalogReady { return }
        if launchLoad == nil {
            launchLoad = Task { await self.performLaunchLoad() }
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if isCatalogReady {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    readyWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.readyWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func markCatalogReady() {
        isCatalogReady = true
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    /// Catalog changes are paused: launch found catalog.json unreadable or
    /// missing, or it has gone missing since (a disk ejected after launch).
    /// Views that offer catalog changes read this up front. Cached and observable
    /// — checking the file system on every render was wasteful and could not
    /// update an open view — and refreshed wherever the catalog is checked, on
    /// disk mounts and unmounts, and by `refreshCatalogPaused()`.
    private(set) var isCatalogPaused = false

    /// Re-check whether catalog changes are paused (file system checks).
    func refreshCatalogPaused() {
        let paused = isCatalogUnavailable || catalogIsMissing
        if paused != isCatalogPaused { isCatalogPaused = paused }
    }

    /// catalog.json is absent, but something says it should exist: its checksum
    /// sidecar is still there, or the folder it lives in is gone (the catalog is
    /// on an external disk that is not mounted). Distinguishes "unreachable" from
    /// "no catalog yet" — the first must never be answered with an empty catalog.
    var catalogIsMissing: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: catalogURL.path) {
            markCatalogSeen()
            return false
        }
        // Once catalog.json has been seen at this path — this session or any
        // earlier one — its absence is a catalog that went away (its folder moved
        // or deleted), never a first import: starting from empty there saved a
        // catalog of just the new files, and the push then copied it over every
        // volume and B2 backup. Remembered across launches because a folder
        // deleted while the app was quit looked exactly like a fresh install.
        return catalogFileSeen
            || defaults.string(forKey: Self.catalogSeenAtPathKey) == catalogURL.path
            || fm.fileExists(atPath: Catalog.checksumURL(for: catalogURL).path)
            || catalogDiskIsNotConnected
    }

    /// Defaults key holding the path catalog.json was last seen at.
    nonisolated static let catalogSeenAtPathKey = "catalogSeenAtPath"

    private func markCatalogSeen() {
        guard !catalogFileSeen else { return }
        catalogFileSeen = true
        if remembersCatalogAcrossLaunches,
           defaults.string(forKey: Self.catalogSeenAtPathKey) != catalogURL.path {
            defaults.set(catalogURL.path, forKey: Self.catalogSeenAtPathKey)
        }
    }

    /// The catalog lives on an external disk (under `/Volumes/<name>/`) whose mount
    /// point is gone. A folder that simply does not exist yet on a mounted disk is
    /// not this — the first save creates it — and must not pause a new setup.
    var catalogDiskIsNotConnected: Bool {
        Self.isOnUnmountedVolume(catalogURL, volumesRoot: volumesRoot)
    }

    nonisolated static func isOnUnmountedVolume(_ url: URL, volumesRoot: URL) -> Bool {
        let root = volumesRoot.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.count > root.count + 1,
              Array(components.prefix(root.count)) == root else { return false }
        let mountPoint = volumesRoot.appendingPathComponent(components[root.count], isDirectory: true)
        // A disk is mounted only if the mount point is the root of a volume.
        // macOS can leave an empty folder behind after a crash or unclean eject
        // (and mount the disk as "<name> 1"), so existence alone is not enough.
        // Symlinks are resolved first: "/Volumes/Macintosh HD" links to "/".
        let isVolume = try? mountPoint.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isVolumeKey]).isVolume
        return isVolume != true
    }

    /// Waits for the launch load, then reports whether the catalog may be
    /// written. Records why not in `lastError` when it may not.
    private func mayWriteCatalog() async -> Bool {
        await waitUntilCatalogReady()
        refreshCatalogPaused()
        if isCatalogPaused {
            lastError = Self.catalogUnavailableMessage
            return false
        }
        return true
    }

    nonisolated static let catalogUnavailableMessage =
        "catalog.json could not be read: it is damaged, or missing from where it should be (for example on a disk that is not connected). Catalog changes are paused — reconnect it and relaunch, or restore the catalog from a backup in Settings."

    struct CatalogUnavailableError: LocalizedError {
        var errorDescription: String? { SyncCoordinator.catalogUnavailableMessage }
    }

    struct CatalogReachableAgainError: LocalizedError {
        let path: String
        var errorDescription: String? {
            "catalog.json is readable again at \(path). Relaunch LumiVault to use it — restoring would replace it with the backup."
        }
    }

    /// catalog.json went away during a catalog session (its folder moved or
    /// deleted, or its disk ejected). The save is refused rather than recreating
    /// the catalog at the old path holding only what this session knew.
    struct CatalogGoneError: LocalizedError {
        let path: String
        var errorDescription: String? {
            "catalog.json is no longer at \(path) — its folder was moved or deleted, or its disk was ejected — so it was not recreated there. Catalog changes are paused: reconnect it and relaunch, or restore the catalog from a backup in Settings."
        }
    }

    struct CatalogDiskNotConnectedError: LocalizedError {
        let path: String
        var errorDescription: String? {
            "The disk that holds catalog.json (\(path)) is not connected. Reconnect it and relaunch LumiVault — restoring now would write a separate copy where the disk mounts."
        }
    }

    /// The coordinator's catalog edits, for use inside `performCatalogEdit` only:
    /// they assume the caller already holds the catalog session.
    ///
    /// Each edit saves catalog.json and throws if that save fails or is refused
    /// (`CatalogGoneError`). By then the caller has usually changed files, so it
    /// has to report that the catalog was not updated — and skip the push, which
    /// would distribute a catalog that disagrees with the one on disk.
    struct CatalogEditor {
        fileprivate let coordinator: SyncCoordinator

        func removeAlbum(name: String, year: String, month: String, day: String) async throws {
            await coordinator.catalogService.removeAlbum(name: name, year: year, month: month, day: day)
            try await coordinator.saveSharedCatalog()
        }

        func removeImage(sha256: String, albumName: String, year: String, month: String, day: String) async throws {
            await coordinator.catalogService.removeImage(sha256: sha256, fromAlbum: albumName, year: year, month: month, day: day)
            try await coordinator.saveSharedCatalog()
        }

        /// Record new B2 file ids, each in its album's entry, with one save.
        /// SwiftData follows once this returns (the records' ids are the primary
        /// album's, the path these updates are for).
        func recordB2FileIds(_ updates: [B2FileIdUpdate]) async throws {
            guard !updates.isEmpty else { return }
            await coordinator.catalogService.recordB2FileIds(updates)
            try await coordinator.saveSharedCatalog()
        }

        /// Before a delete's catalog edit: other albums' entries for `records` that
        /// recorded a B2 file the delete removed are relinked to the file at their
        /// own album's path (`ReconciliationService.relinkUpdates`). Staged in the
        /// shared catalog only: the delete's edit saves it, and a failed save
        /// reloads the catalog from disk, dropping it with the rest.
        func stageRelinks(
            of records: [ImageRecord], deletedB2FileIds: Set<String>, excludingAlbum albumPath: String
        ) async {
            guard let credentials = B2Credentials.load() else { return }
            let survivors = records.filter(\.isLive).map {
                ReconciliationService.SurvivingPhoto(sha256: $0.sha256, isEncrypted: $0.isEncrypted, sizeBytes: $0.sizeBytes)
            }
            let b2 = B2Service()
            let updates = await ReconciliationService.relinkUpdates(
                after: deletedB2FileIds, survivors: survivors,
                catalog: await coordinator.catalogService.currentCatalog(), excludingAlbum: albumPath
            ) { album in
                guard let files = try? await b2.listAllFiles(bucketId: credentials.bucketId, credentials: credentials,
                                                             prefix: album + "/") else { return nil }
                return Dictionary(files.map { (String($0.fileName.dropFirst(album.count + 1)), $0) },
                                  uniquingKeysWith: { first, _ in first })
            }
            await coordinator.catalogService.recordB2FileIds(updates)
        }

        /// Set these records' B2 ids from the catalog by the library's rule
        /// (`ImageRecord.libraryB2FileId`) — after a delete, say: a photo still in
        /// other albums may have kept the deleted album's (now dead) file id.
        func refreshLibraryB2FileIds(of records: [ImageRecord]) async {
            let live = records.filter(\.isLive)
            guard !live.isEmpty else { return }
            let shas = Set(live.map(\.sha256))
            let ids = await coordinator.catalogService.currentCatalog().b2FileIdsByAlbum(for: shas)
            for record in live where record.isLive {
                let id = record.libraryB2FileId(from: ids[record.sha256] ?? [:])
                if record.b2FileId != id { record.b2FileId = id }
            }
        }
    }

    /// Every B2 file id the shared catalog records, in any album.
    func catalogB2FileIds() async -> Set<String> {
        await catalogService.currentCatalog().allB2FileIds
    }

    /// Run a catalog edit after files have already changed, and describe its
    /// failure instead of throwing: the caller cannot undo the file changes, so it
    /// finishes its own bookkeeping and reports this. Nil when the edit saved.
    static func catalogNotUpdated(
        after done: String = "The files were deleted",
        then consequence: String? = nil,
        _ edit: () async throws -> Void
    ) async -> String? {
        do {
            try await edit()
            return nil
        } catch {
            return ["\(done), but catalog.json was not updated.", error.localizedDescription, consequence]
                .compactMap { $0 }.joined(separator: " ")
        }
    }

    /// What a delete whose catalog save failed tells the user: its records stay,
    /// matching catalog.json, so the delete can simply be repeated.
    nonisolated static let deleteCanBeRepeated =
        "It stays listed, so you can delete it again once catalog.json can be saved."

    fileprivate func saveSharedCatalog() async throws {
        do {
            try await saveCatalog(from: catalogService)
        } catch {
            // Keep the shared catalog what is on disk. Left holding the unsaved edit,
            // it diverged from catalog.json: the next reload brought the entry back
            // while callers had already dropped its records. A catalog that has gone
            // missing cannot be reloaded; changes are paused until it is restored.
            if FileManager.default.fileExists(atPath: catalogURL.path) {
                try? await catalogService.load(from: catalogURL)
            }
            throw error
        }
    }

    /// Save `service`'s catalog to catalog.json, for a caller holding the catalog
    /// session (an edit, or an import through `PipelinedImportCoordinator`).
    /// Refuses with `CatalogGoneError` when catalog.json has gone missing since
    /// the session checked it: the save would create its folder again and leave a
    /// catalog holding only this session's view, which the next push then copied
    /// over every backup.
    func saveCatalog(from service: CatalogService) async throws {
        refreshCatalogPaused()
        if catalogIsMissing {
            // The edit this refuses stays in memory with nothing on disk to reload,
            // so the shared catalog no longer matches catalog.json. Paused until a
            // restore or relaunch, as the error says: a remount alone used to lift
            // the pause, and the next save wrote the refused edit out.
            isCatalogUnavailable = true
            refreshCatalogPaused()
            throw CatalogGoneError(path: catalogURL.path)
        }
        if isCatalogUnavailable { throw CatalogUnavailableError() }
        try await service.save(to: catalogURL)
        // A first import creates catalog.json: from here its absence means it went away.
        markCatalogSeen()
    }

    /// Run a destructive flow — a delete or a heal — as one catalog session, from
    /// before the first file is touched until the catalog records it. Waits for
    /// launch, then for any import, sync or restore in progress, and throws
    /// `CatalogUnavailableError` (having touched nothing) when catalog changes are
    /// paused. Checking first and taking the session only for the catalog step let
    /// files be deleted and then left the catalog update waiting behind an import
    /// — a quit in between left catalog entries for files that were gone.
    /// Never call `pushAfterLocalChange` or another session-taking method from
    /// `body`: the session is not re-entrant.
    ///
    /// `onWait` runs if another session holds the catalog, so the caller can show
    /// that it is waiting. `body` should read the records it acts on itself —
    /// whatever it captured before may have changed or gone while it waited.
    func performCatalogEdit<T>(
        onWait: (() -> Void)? = nil,
        _ body: (CatalogEditor) async throws -> T
    ) async throws -> T {
        // Launch may still be loading (a PAR2 repair, a large hydration): that is
        // waiting too, and the caller can cancel it like the session wait.
        if !isCatalogReady { onWait?() }
        try await waitUntilCatalogReadyOrCancelled()
        return try await withCatalogSession(onWait: onWait) {
            refreshCatalogPaused()
            if isCatalogPaused { throw CatalogUnavailableError() }
            return try await body(CatalogEditor(coordinator: self))
        }
    }

    /// Prepare a sheet's own `CatalogService` for an import or resync: wait for
    /// launch (cancellably), refuse while the catalog is unavailable, and load the
    /// on-disk catalog — throwing if one exists but cannot be read. An import must
    /// never continue from an empty catalog: its save would replace the real one
    /// with a catalog holding only the files it just imported.
    func loadCatalogForImport(into service: CatalogService) async throws {
        try await waitUntilCatalogReadyOrCancelled()
        refreshCatalogPaused()
        if isCatalogPaused { throw CatalogUnavailableError() }
        guard FileManager.default.fileExists(atPath: catalogURL.path) else { return } // first import
        try await service.load(from: catalogURL)
    }

    /// Run an import or resync as one catalog session: wait for launch, take the
    /// session (both cancellably), load the catalog into `service`, run `body`,
    /// then reload the shared catalog from disk before letting the next session
    /// in — so a sync or delete that follows starts from what the import saved,
    /// even when the import was cancelled part-way or skipped its push.
    ///
    /// `onWait` runs if another session holds the catalog, so the sheet can say it
    /// is waiting rather than look stalled; the body starts once it is over.
    func performCatalogImport(
        into service: CatalogService,
        onWait: (() -> Void)? = nil,
        _ body: () async throws -> Void
    ) async throws {
        if !isCatalogReady { onWait?() }
        try await waitUntilCatalogReadyOrCancelled()
        try await withCatalogSession(onWait: onWait) {
            // Refresh on every exit, before the session is released: a cancelled
            // or failed import may still have saved what it archived so far.
            do {
                try await loadCatalogForImport(into: service)
                try await body()
            } catch {
                await refreshSharedCatalogAfterImport()
                throw error
            }
            await refreshSharedCatalogAfterImport()
        }
    }

    private func refreshSharedCatalogAfterImport() async {
        guard !isCatalogUnavailable else { return }
        try? await catalogService.load(from: catalogURL)
    }

    /// Hand the launch notice to the first window that asks for it.
    func takeCatalogNotice() -> CatalogNotice? {
        defer { pendingCatalogNotice = nil }
        return pendingCatalogNotice
    }

    /// Run `body` holding the catalog session. Waiting for it is cancellable.
    func withCatalogSession<T>(onWait: (() -> Void)? = nil, _ body: () async throws -> T) async throws -> T {
        try await acquireCatalogSession(onWait: onWait)
        defer { releaseCatalogSession() }
        return try await body()
    }

    /// How many operations are waiting for the catalog session. For tests, which
    /// wait on this instead of sleeping and hoping the operation got there.
    var catalogSessionQueueLength: Int { sessionQueue.count }

    private func acquireCatalogSession(onWait: (() -> Void)? = nil) async throws {
        if !sessionHeld {
            sessionHeld = true
            return
        }
        onWait?()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sessionQueue.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.sessionQueue.firstIndex(where: { $0.id == id }) {
                    self.sessionQueue.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
        // Resumed normally: the releasing holder handed the session to us.
    }

    private func releaseCatalogSession() {
        if sessionQueue.isEmpty {
            sessionHeld = false
        } else {
            sessionQueue.removeFirst().continuation.resume()  // hand over; stays held
        }
    }

    // MARK: - Public API

    func performSync() async {
        guard await mayWriteCatalog() else {
            syncStatus = .error
            return
        }
        guard syncService != nil else { return }
        // At most one waiting: a request that arrives while one waits for the
        // session joins it (that run has not pulled yet). One that arrives while a
        // sync is running is remembered and gets one more run afterwards — the
        // running one has already pulled and would miss what changed since.
        if syncQueued { return }
        if isSyncing {
            syncRequestedDuringRun = true
            return
        }
        syncQueued = true

        var synced = false
        do {
            // Held for pull → merge → save: an import or restore must not load the
            // catalog mid-merge and later save its pre-merge copy over the result.
            // Status is claimed only once the session is ours — waiting behind a long
            // import is not "syncing" — and sync is re-checked then, because the user
            // may have turned it off while this waited.
            try await withCatalogSession {
                syncQueued = false
                // Re-check once the session is ours: the catalog may have gone
                // missing while this waited (a disk ejected, its folder moved), and
                // the merge's save would recreate it at the old path.
                if isCatalogUnavailable || catalogIsMissing {
                    syncStatus = .error
                    lastError = Self.catalogUnavailableMessage
                    refreshCatalogPaused()   // views offering changes show it now
                    return
                }
                // Turned off while waiting: nothing to do, nothing to report.
                guard defaults.bool(forKey: "iCloudSyncEnabled"), let service = syncService else { return }
                // Unavailable (signed out, say) is an error the user has to see.
                guard await service.isICloudAvailable else {
                    syncStatus = .error
                    lastError = SyncService.SyncError.iCloudUnavailable.localizedDescription
                    return
                }
                isSyncing = true
                syncRequestedDuringRun = false
                defer { isSyncing = false }
                syncStatus = .syncing
                lastError = nil
                let beforeMerge = await catalogService.currentCatalog()
                do {
                    let hasRemoteChanges = try await service.sync()
                    noteICloudMerged(from: beforeMerge, remoteChanges: hasRemoteChanges)
                    if let hook = afterSyncPassForTesting { await hook() }
                    if hasRemoteChanges {
                        // Rebuild SwiftData from the merged catalog so @Query-backed views reflect
                        // albums/images that arrived from other Macs. Without this, a second Mac
                        // pulls catalog.json but the sidebar and grid stay empty. Skipped when the
                        // sync was an echo of our own push — hydration is expensive main-actor work.
                        let merged = await catalogService.currentCatalog()
                        hydrateSwiftData(from: merged)
                    }
                    // Status while still holding the session: set after releasing it,
                    // it overwrote whatever the next sync (already running, or
                    // failed) had set.
                    syncStatus = .synced
                    lastSyncedAt = .now
                    synced = true
                } catch {
                    syncStatus = .error
                    lastError = error.localizedDescription
                    // Gone mid-sync: the merge is in memory and in iCloud, not on
                    // disk or in the library. Paused until a restore or relaunch,
                    // as for a refused save — a remount alone must not resume from
                    // that copy.
                    if case SyncService.SyncError.localCatalogGone = error {
                        isCatalogUnavailable = true
                    } else if case SyncService.SyncError.remoteCatalogUnsupported = error {
                        // A newer version's catalog is in iCloud now: the next push
                        // must not overwrite it with a plain push.
                        mergedICloudThisLaunch = false
                    } else if await catalogService.currentCatalog() != beforeMerge,
                              FileManager.default.fileExists(atPath: catalogURL.path) {
                        // The merge changed the shared catalog, then writing it to
                        // iCloud or disk failed: drop it for what is on disk. Kept, the
                        // next edit saved it while the library never got it — and the
                        // next sync, seeing nothing new, never hydrated it. The next
                        // sync merges again.
                        try? await catalogService.load(from: catalogURL)
                    }
                    refreshCatalogPaused()
                }
            }
        } catch {
            syncQueued = false  // cancelled while waiting for the session
        }

        if synced {
            await syncSettings()
        }
        if syncRequestedDuringRun {
            syncRequestedDuringRun = false
            await performSync()
        }
    }

    /// Push local catalog to iCloud after a local mutation (export, delete, etc.),
    /// and distribute catalog.json to all external volumes and B2.
    ///
    /// - Parameter reloadFromDisk: When `true` (default), reloads the catalog from disk before
    ///   distributing. Set to `false` when the in-memory catalog was already updated directly
    ///   (e.g. after a delete's `performCatalogEdit`), so the reload does not risk
    ///   restoring stale data if the prior save failed silently.
    ///
    /// Takes the catalog session for the reload, the snapshot and the iCloud
    /// write, so never call it while holding one (from an import or edit body).
    /// Unsessioned, a reload could land between a sync's merge and its save, or
    /// a delete's edit and its save, and that save then wrote the stale disk copy
    /// back. Volumes and B2 get the snapshot afterwards, outside the session.
    func pushAfterLocalChange(reloadFromDisk: Bool = true) async {
        guard await mayWriteCatalog() else { return }
        let snapshot: Catalog
        let generation: Int
        do {
            (snapshot, generation) = try await withCatalogSession {
                if isCatalogUnavailable || catalogIsMissing {
                    refreshCatalogPaused()
                    throw CatalogUnavailableError()   // went missing while this waited
                }
                if reloadFromDisk {
                    // Reload local catalog to pick up changes made by external CatalogService instances
                    try? await catalogService.load(from: catalogURL)
                }
                if defaults.bool(forKey: "iCloudSyncEnabled"), let service = syncService {
                    if mergedICloudThisLaunch {
                        try? await service.pushToICloud()
                    } else {
                        // First push this launch: merge (which also pushes) instead
                        // of overwriting what other Macs added. A merge that brought
                        // remote changes reloads the views.
                        let beforeMerge = await catalogService.currentCatalog()
                        do {
                            let remoteChanges = try await service.sync()
                            noteICloudMerged(from: beforeMerge, remoteChanges: remoteChanges)
                            if remoteChanges {
                                hydrateSwiftData(from: await catalogService.currentCatalog())
                            }
                        } catch is DecodingError {
                            // iCloud's copy does not decode and does not claim a newer
                            // format — damaged — so there is nothing to merge: replace
                            // it with this Mac's, as a push always did. Left alone, no
                            // push would ever repair it. (One whose version is newer
                            // than this build reads throws remoteCatalogUnsupported
                            // instead, and is left alone.)
                            if (try? await service.pushToICloud()) != nil { mergedICloudThisLaunch = true }
                        } catch SyncService.SyncError.localCatalogGone {
                            // Gone mid-merge: the merge is in memory, not on disk. As
                            // in performSync, paused until restore or relaunch — and
                            // nothing distributed, which would send the unsaved copy
                            // to every volume and B2.
                            isCatalogUnavailable = true
                            refreshCatalogPaused()
                            throw CatalogUnavailableError()
                        } catch SyncService.SyncError.remoteCatalogUnsupported {
                            // Written by a newer version: left alone, and the volumes
                            // and B2 still get this push. Said here too — a sync says
                            // it, but a later success can clear that.
                            lastError = SyncService.SyncError.remoteCatalogUnsupported.localizedDescription
                        } catch {
                            // The merge already changed the shared catalog, then
                            // writing it to iCloud or disk failed: drop it for what is
                            // on disk (as performSync does — kept, the next edit saved
                            // it while the library never got it) and distribute
                            // nothing. Otherwise iCloud was unreachable (a plain push
                            // fails too) and the next push tries the merge again.
                            if await catalogService.currentCatalog() != beforeMerge {
                                if FileManager.default.fileExists(atPath: catalogURL.path) {
                                    try? await catalogService.load(from: catalogURL)
                                }
                                throw error
                            }
                        }
                    }
                }
                pushGeneration += 1
                return (await catalogService.currentCatalog(), pushGeneration)
            }
        } catch is CancellationError {
            return  // cancelled while waiting
        } catch {
            // The catalog went missing, or the first push's merge could not be
            // written: nothing reached iCloud, the volumes or B2. Say so — the edit
            // that asked for this push has already reported success.
            lastError = error is CatalogUnavailableError
                ? Self.catalogUnavailableMessage
                : "The catalog was not distributed: \(error.localizedDescription)"
            return
        }
        let catalog = snapshot
        if let hook = beforeDistributionForTesting { await hook(generation) }

        await distributionLock.wait()
        defer { Task { await self.distributionLock.signal() } }
        // A newer snapshot has already gone out: writing this one would put an
        // older catalog back on the volumes and B2.
        guard generation > distributedGeneration else { return }
        distributedGeneration = generation

        // Backup to all external volumes
        let volumeSnapshots = await MainActor.run {
            resolveVolumeSnapshots()
        }
        let volumeErrors = await backupService.backupToVolumes(catalog: catalog, volumes: volumeSnapshots)
        for error in volumeErrors {
            print("[CatalogBackup] Volume: \(error)")
        }

        // Backup to B2 if enabled
        let b2Enabled = await MainActor.run {
            defaults.bool(forKey: "b2Enabled")
        }
        if b2Enabled, let credentials = loadB2Credentials() {
            if let error = await backupService.backupToB2(catalog: catalog, credentials: credentials) {
                print("[CatalogBackup] B2: \(error)")
            }
        }
    }

    /// Restore a catalog from a given source, save it locally, and reload.
    ///
    /// Allowed while the catalog is unavailable — restoring is how the user gets
    /// out of that state.
    func restoreCatalog(from source: RestoreSource, onWait: (() -> Void)? = nil) async throws -> Catalog {
        // Launch may still be loading (a PAR2 repair, a large hydration): waiting too.
        if !isCatalogReady { onWait?() }
        await waitUntilCatalogReady()
        // Writing the restored catalog while its disk is unplugged would create the
        // folder at the mount path on the boot volume and clear the pause, leaving
        // the app on a copy that diverges from the real one when the disk returns.
        if catalogDiskIsNotConnected {
            throw CatalogDiskNotConnectedError(path: catalogURL.path)
        }
        let catalog: Catalog
        switch source {
        case .volume(let url):
            catalog = try await backupService.restoreFromVolume(volumeURL: url)
        case .b2(let credentials):
            catalog = try await backupService.restoreFromB2(credentials: credentials)
        case .file(let url):
            catalog = try await backupService.restoreFromFile(url: url)
        case .iCloud:
            guard let service = syncService, let remote = try await service.readICloudCatalog() else {
                throw NoICloudCatalogError()
            }
            catalog = remote
        }

        // Save and adopt the restored catalog through the catalog actor, so this
        // write is ordered with every other save of catalog.json and its .sha256 /
        // .par2 sidecars. Writing it from a separate task could interleave with a
        // concurrent save and leave the catalog and its checksum mismatched.
        //
        // Inside a catalog session, so a restore neither lands mid-import (and gets
        // overwritten by the import's save) nor mid-sync. `onWait` lets the restore
        // UI say why it has not finished while an import holds the catalog.
        let wasPaused = try await withCatalogSession(onWait: onWait) {
            // Re-check once the session is ours — the disk may have gone while
            // this waited.
            if catalogDiskIsNotConnected {
                throw CatalogDiskNotConnectedError(path: catalogURL.path)
            }
            // Paused because catalog.json was missing at launch, and now it is
            // back and readable (the disk was reconnected): restoring would
            // replace the current catalog with an older backup. Relaunching
            // picks it up instead.
            if isCatalogUnavailable, FileManager.default.fileExists(atPath: catalogURL.path) {
                // Decoded off the main thread, like every other catalog load.
                let url = catalogURL
                let readable = await Task.detached(priority: .userInitiated) {
                    (try? Catalog.load(from: url)) != nil
                }.value
                if readable { throw CatalogReachableAgainError(path: url.path) }
            }
            // Read once the session is ours: an import or delete that held it may
            // have found the catalog gone and paused changes while this waited.
            let wasPaused = isCatalogUnavailable || catalogIsMissing
            try await adoptCatalog(catalog, leavingPause: wasPaused)
            return wasPaused
        }

        // Volume and B2 copies are deliberately NOT overwritten: the restore may be
        // older than some of them (restoring last month's B2 copy would erase
        // yesterday's on a volume), and they are the user's other ways back. They
        // update with the next local change.
        if wasPaused { resumeSyncAfterPause() }
        return catalog
    }

    /// Save `catalog` as catalog.json and make it the current catalog, leaving any
    /// paused state. Call holding the catalog session.
    private func adoptCatalog(_ catalog: Catalog, leavingPause: Bool) async throws {
        try await catalogService.replace(with: catalog, savingTo: catalogURL)
        isCatalogUnavailable = false
        catalogFailedToDecode = false
        // Remote changes piled up during a pause: the first push after it must
        // merge, not overwrite, should the sync that follows fail. Not for an
        // ordinary restore: rolling back a bad import must not be merged undone.
        if leavingPause { mergedICloudThisLaunch = false }
        markCatalogSeen()
        refreshCatalogPaused()
        catalogIntegrity = .valid
        // Any launch notice is about the catalog just replaced — a window opened
        // later must not warn about it.
        pendingCatalogNotice = nil
        if lastError == Self.catalogUnavailableMessage { lastError = nil }

        // Rebuild SwiftData from the adopted catalog so @Query-backed views populate.
        // The catalog is the authoritative source for filename/size/par2/b2/encryption
        // fields; local-only state (storageLocations, perceptualHash, thumbnailState) is
        // preserved when a record already exists and is rediscovered by sync/verify
        // flows otherwise.
        hydrateSwiftData(from: catalog)
    }

    /// Leaving the paused state: syncs were refused the whole time (the launch
    /// sync left `syncStatus` at .error). Catch iCloud up — a sync merges, so it
    /// loses nothing and picks up whatever is newer there. In its own task, run
    /// after the caller's session is released, so the caller does not wait on iCloud.
    private func resumeSyncAfterPause() {
        if syncStatus == .error { syncStatus = .idle }
        if defaults.bool(forKey: "iCloudSyncEnabled"), syncService != nil {
            Task { await self.performSync() }
        }
    }

    /// Changes are paused because catalog.json is missing — not undecodable, and
    /// not on a disk that is merely unplugged — so rebuilding it from this Mac's
    /// library is a way out for someone with no backup to restore. Checks the
    /// file system.
    var canRebuildCatalog: Bool {
        isCatalogPaused && !catalogStillUndecodable && !catalogDiskIsNotConnected
            && !FileManager.default.fileExists(atPath: catalogURL.path)
    }

    /// Replace a missing catalog.json with one rebuilt from this Mac's library
    /// (SwiftData), which still lists every album and photo the lost catalog
    /// did, unless another Mac added them. An empty catalog was no way out: the
    /// next push would have copied it over every backup of what the library
    /// still shows. Refuses when catalog.json is undecodable (restore instead),
    /// readable again, or on a disk that is not connected.
    ///
    /// `onWait` runs if launch or other catalog work holds the catalog, so the
    /// caller can say why it has not finished. Returns false when there was
    /// nothing to rebuild: the catalog came back, or was restored, meanwhile.
    @discardableResult
    func rebuildCatalogFromLibrary(onWait: (() -> Void)? = nil) async throws -> Bool {
        if !isCatalogReady { onWait?() }
        await waitUntilCatalogReady()
        let rebuilt = try await withCatalogSession(onWait: onWait) {
            refreshCatalogPaused()
            guard isCatalogPaused else { return false }  // restored meanwhile: nothing to replace
            if catalogDiskIsNotConnected { throw CatalogDiskNotConnectedError(path: catalogURL.path) }
            if catalogStillUndecodable { throw CatalogUnavailableError() }
            if FileManager.default.fileExists(atPath: catalogURL.path) {
                throw CatalogReturnedError(path: catalogURL.path)
            }
            guard let context = modelContainer?.mainContext else { throw CatalogUnavailableError() }
            var catalog = Self.catalogFromLibrary(context)
            // An empty library (its store was reset, say) would rebuild the empty
            // catalog this exists to avoid, and the next push would copy it over
            // every backup. Albums without photos are left out of the rebuild, so
            // a library of only those counts as empty too.
            if catalog.years.isEmpty { throw NothingToRebuildError() }
            // A catalog that went missing mid-session is still loaded here, with its
            // deletion markers; keep those for what the library no longer has, so a
            // merge with another Mac's copy cannot bring back what this one deleted.
            let loaded = await catalogService.currentCatalog()
            catalog.deletions = Self.tombstones(loaded.deletions ?? [], absentFrom: catalog)
            // Its entries too: the library keeps no update stamps, so a rebuilt entry
            // dated by its record lost every merge to iCloud's older copy — a heal's
            // new B2 id (not yet pushed) came back as the dead one.
            catalog = Self.carryingVersions(from: loaded, into: catalog)
            try await adoptCatalog(catalog, leavingPause: true)   // only offered while paused
            return true
        }
        // iCloud's copy merges in, bringing back what other Macs added.
        if rebuilt { resumeSyncAfterPause() }
        return rebuilt
    }

    struct NothingToRebuildError: LocalizedError {
        var errorDescription: String? {
            "This Mac's library has no photos, so a rebuilt catalog would hold nothing — and the next change would copy that over your backups. Restore the catalog from a backup, or start fresh if you have none."
        }
    }

    /// catalog.json reappeared before a rebuild or fresh start could run.
    struct CatalogReturnedError: LocalizedError {
        let path: String
        var errorDescription: String? {
            "catalog.json is at \(path) again. Relaunch LumiVault to load it — rebuilding or starting fresh would replace it."
        }
    }

    struct LoadedCatalogNotEmptyError: LocalizedError {
        var errorDescription: String? {
            "catalog.json is missing, but the catalog LumiVault still has loaded lists photos this Mac's library does not. Starting fresh would lose them — restore the catalog from a backup instead."
        }
    }

    struct LibraryNotEmptyError: LocalizedError {
        var errorDescription: String? {
            "This Mac's library still holds photos. Rebuild the catalog from it instead of starting fresh."
        }
    }

    /// The library holds no photo records at all: nothing to rebuild a catalog
    /// from (the rebuild keeps every record), and nothing a fresh start could lose
    /// — any record may hold the only copy of an encryption nonce. With a missing
    /// catalog, starting fresh is offered instead. A library that cannot be read
    /// counts as not empty: this is the only guard on starting fresh. A count, so
    /// a view can afford it.
    var libraryIsEmpty: Bool {
        guard let context = modelContainer?.mainContext,
              let count = try? context.fetchCount(FetchDescriptor<ImageRecord>()) else { return false }
        return count == 0
    }

    struct StartFreshIncompleteError: LocalizedError {
        let folder: String
        var errorDescription: String? {
            "The old catalog's checksum files in \(folder) could not be removed, and they keep catalog changes paused. Remove catalog.json.sha256 and the catalog.json PAR2 files there, then try again."
        }
    }

    /// The way out for a missing catalog with an empty library and no backup —
    /// someone who deleted their archive to start over. Forgets that a catalog
    /// lived at this path and leaves the pause without writing one, so the next
    /// import starts a new catalog as a first install does. Its sidecars, left
    /// behind, go too: they would keep marking the catalog as expected. Refused
    /// unless the library is empty (rebuild instead), and in the cases rebuild is.
    /// Returns false when the catalog came back, or was restored, meanwhile.
    @discardableResult
    func startFreshWithoutCatalog(onWait: (() -> Void)? = nil) async throws -> Bool {
        if !isCatalogReady { onWait?() }
        await waitUntilCatalogReady()
        let started = try await withCatalogSession(onWait: onWait) {
            refreshCatalogPaused()
            guard isCatalogPaused else { return false }  // restored meanwhile
            if catalogDiskIsNotConnected { throw CatalogDiskNotConnectedError(path: catalogURL.path) }
            if catalogStillUndecodable { throw CatalogUnavailableError() }
            if FileManager.default.fileExists(atPath: catalogURL.path) {
                throw CatalogReturnedError(path: catalogURL.path)
            }
            guard libraryIsEmpty else { throw LibraryNotEmptyError() }
            // Nor while the catalog still loaded (one that went missing mid-session)
            // lists photos the library lacks: the fresh start clears it, and with
            // it the only copy of their entries — encryption nonces included.
            guard await catalogService.currentCatalog().years.isEmpty else { throw LoadedCatalogNotEmptyError() }
            // The leftover sidecars first, and nothing else touched unless they go:
            // a checksum file that stays keeps the catalog "expected", and a half
            // reset (marker, loaded catalog and pause latch gone) let a catalog.json
            // that came back be overwritten by the next sync from an empty start.
            Catalog.removeSidecars(of: catalogURL)
            if FileManager.default.fileExists(atPath: Catalog.checksumURL(for: catalogURL).path) {
                throw StartFreshIncompleteError(folder: catalogURL.deletingLastPathComponent().path)
            }
            // Only this catalog's marker: a test process runs against a temporary
            // library in the real defaults domain, whose marker it must not clear.
            if defaults.string(forKey: Self.catalogSeenAtPathKey) == catalogURL.path {
                defaults.removeObject(forKey: Self.catalogSeenAtPathKey)
            }
            catalogFileSeen = false
            // Whatever is still loaded (a catalog that went missing mid-session,
            // refused edits included) must not become the new catalog's content.
            await catalogService.clear()
            // Albums left with no photos go; there are no photo records (that is
            // what "empty" requires), so nothing stale is left to dedupe against.
            discardEmptyAlbums()
            isCatalogUnavailable = false
            catalogFailedToDecode = false    // as in adoptCatalog
            catalogIntegrity = nil
            mergedICloudThisLaunch = false   // as in adoptCatalog
            refreshCatalogPaused()
            pendingCatalogNotice = nil
            if lastError == Self.catalogUnavailableMessage { lastError = nil }
            return true
        }
        // A sync now merges iCloud's catalog, if it has one, into the new start.
        if started { resumeSyncAfterPause() }
        return started
    }

    /// Delete albums with no photos — all an empty library may still hold.
    private func discardEmptyAlbums() {
        guard let context = modelContainer?.mainContext else { return }
        for album in (try? context.fetch(FetchDescriptor<AlbumRecord>())) ?? [] where album.images.isEmpty {
            context.delete(album)
        }
        try? context.save()
    }

    /// The deletion markers in `tombstones` for items `catalog` does not hold; nil
    /// when none are left. A marker for something the catalog still lists would
    /// contradict it.
    nonisolated static func tombstones(_ tombstones: [CatalogTombstone], absentFrom catalog: Catalog) -> [CatalogTombstone]? {
        let kept = tombstones.filter { tombstone in
            guard let album = catalog.years[tombstone.year]?.months[tombstone.month]?
                .days[tombstone.day]?.albums[tombstone.album] else { return true }
            guard let sha = tombstone.sha256 else { return false }
            return !album.images.contains { $0.sha256 == sha }
        }
        return kept.isEmpty ? nil : kept
    }

    /// The catalog this Mac's library describes: every album and its images, as
    /// hydration would read them back. The library does not keep encrypted sizes,
    /// so those are left out (nothing reads them, and a merge with a copy that has
    /// them keeps theirs), and keeps one date per photo — its import time, or its
    /// album's date when hydrated — which stands in for the entry's own. Albums
    /// with no photos are left out: deleting an album's last photo drops it from
    /// the catalog but leaves its record.
    static func catalogFromLibrary(_ context: ModelContext) -> Catalog {
        // Album slots → their records. A photo that lost its album memberships (the
        // documented failed migration drops every one, records intact) is filed
        // under the album its stored bytes' path names, `year/month/day/album/file`
        // — left out, a rebuild found nothing, and a fresh start deleted it.
        struct Slot: Hashable { let year, month, day, name: String }
        var slots: [Slot: (addedAt: Date, records: [ImageRecord])] = [:]
        func add(_ records: [ImageRecord], to slot: Slot, addedAt: Date) {
            var entry = slots[slot] ?? (addedAt, [])
            entry.addedAt = min(entry.addedAt, addedAt)
            let known = Set(entry.records.map(\.sha256))
            entry.records += records.filter { !known.contains($0.sha256) }
            slots[slot] = entry
        }
        for album in (try? context.fetch(FetchDescriptor<AlbumRecord>())) ?? [] where !album.images.isEmpty {
            add(album.images, to: Slot(year: album.year, month: album.month, day: album.day, name: album.name),
                addedAt: album.addedAt)
        }
        for record in (try? context.fetch(FetchDescriptor<ImageRecord>())) ?? [] where record.albums.isEmpty {
            if let stored = storedAlbumSlot(of: record) {
                add([record], to: Slot(year: stored.0, month: stored.1, day: stored.2, name: stored.3),
                    addedAt: record.addedAt)
            } else {
                // No path to file it by (a B2-only photo, or a store rebuilt from a
                // catalog, has no stored location): kept under a recovery album,
                // dated by its import, with its B2 id and encryption fields. Every
                // such record: what it holds (a nonce) may exist nowhere else, and
                // one left out was lost to the catalog the rebuild pushes everywhere.
                let date = recoveryDateFormatter.string(from: record.addedAt).split(separator: "-").map(String.init)
                add([record], to: Slot(year: date[0], month: date[1], day: date[2], name: recoveredAlbumName),
                    addedAt: record.addedAt)
            }
        }

        var catalog = Catalog(version: 1, lastUpdated: .now, years: [:])
        for (slot, entry) in slots {
            let slotKey = "\(slot.year)/\(slot.month)/\(slot.day)/\(slot.name)"
            let images = entry.records
                .sorted { ($0.addedAt, $0.sha256) < ($1.addedAt, $1.sha256) }
                .map { record in
                    CatalogImage(
                        filename: record.filename,
                        sha256: record.sha256,
                        sizeBytes: record.sizeBytes,
                        par2Filename: record.par2Filename,
                        // The library keeps one id per photo, its primary album's:
                        // that album's entry records it, and no other album's — its
                        // file is at that album's path only.
                        b2FileId: record.primaryAlbumKey.map { $0 == slotKey } ?? true ? record.b2FileId : nil,
                        encryptionAlgorithm: record.isEncrypted ? "AES-256-GCM" : nil,
                        encryptionKeyId: record.encryptionKeyId,
                        encryptionNonce: record.encryptionNonce?.base64EncodedString(),
                        addedAt: record.addedAt,
                        mediaType: record.mediaType == .video ? MediaType.video.rawValue : nil,
                        durationSeconds: record.durationSeconds
                    )
                }
            var year = catalog.years[slot.year] ?? CatalogYear(months: [:])
            var month = year.months[slot.month] ?? CatalogMonth(days: [:])
            var day = month.days[slot.day] ?? CatalogDay(albums: [:])
            day.albums[slot.name] = CatalogAlbum(addedAt: entry.addedAt, images: images)
            month.days[slot.day] = day
            year.months[slot.month] = month
            catalog.years[slot.year] = year
        }
        return catalog
    }

    /// A rebuilt catalog's entries, as the still-loaded catalog (one that went
    /// missing mid-session) has them. An entry it also holds, at the same album,
    /// takes its dates when the two agree on the B2 file and its encryption, and is
    /// replaced by it whole when they don't: the loaded catalog is the one ahead —
    /// a merge or an edit whose save found the catalog gone stays in memory, and
    /// the library never gets it. (Stamped as the newer instead, the library's
    /// stale copy beat a heal or a re-import on every Mac.)
    nonisolated static func carryingVersions(from loaded: Catalog, into rebuilt: Catalog) -> Catalog {
        var result = rebuilt
        for (y, year) in rebuilt.years {
            for (m, month) in year.months {
                for (d, day) in month.days {
                    for (name, album) in day.albums {
                        guard let loadedAlbum = loaded.years[y]?.months[m]?.days[d]?.albums[name] else { continue }
                        let loadedBySHA = Dictionary(loadedAlbum.images.map { ($0.sha256, $0) },
                                                     uniquingKeysWith: { first, _ in first })
                        var updated = album
                        for index in updated.images.indices {
                            guard let old = loadedBySHA[updated.images[index].sha256] else { continue }
                            let new = updated.images[index]
                            if new.b2FileId == old.b2FileId, new.encryptionAlgorithm == old.encryptionAlgorithm,
                               new.encryptionKeyId == old.encryptionKeyId, new.encryptionNonce == old.encryptionNonce {
                                updated.images[index].addedAt = old.addedAt
                                updated.images[index].updatedAt = old.updatedAt
                            } else {
                                updated.images[index] = old
                            }
                        }
                        result.years[y]?.months[m]?.days[d]?.albums[name] = updated
                    }
                }
            }
        }
        return result
    }

    /// Where a rebuild files photos that lost their album and have no stored path.
    nonisolated static let recoveredAlbumName = "Recovered"

    nonisolated private static let recoveryDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// The album a record's first stored copy lives under, from its relative path
    /// `year/month/day/album/filename`; nil when it has none or the path is not
    /// a safe album path.
    static func storedAlbumSlot(of record: ImageRecord) -> (String, String, String, String)? {
        guard let path = record.storageLocations.first?.relativePath else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 5,
              PathComponentValidation.isSafeAlbum(year: parts[0], month: parts[1], day: parts[2], albumName: parts[3])
        else { return nil }
        return (parts[0], parts[1], parts[2], parts[3])
    }

    /// Hydrate only when SwiftData's image count doesn't match the catalog —
    /// a cheap proxy for "the store was lost or is stale." Keeps launch fast in
    /// the common case (counts match → no full hydration) while still repairing
    /// an empty/reset store even when catalog.json already agrees with iCloud.
    @MainActor
    private func hydrateSwiftDataIfStale(catalog: Catalog) {
        guard let container = modelContainer else { return }
        let context = container.mainContext
        if Self.isHydrationStale(catalog: catalog, context: context) {
            Self.hydrate(catalog: catalog, into: context)
        }
    }

    @MainActor
    private func hydrateSwiftData(from catalog: Catalog) {
        guard let container = modelContainer else { return }
        // Hydrate on the SAME context the UI observes (mainContext), not a fresh
        // ModelContext(container). Deleting records via a second context leaves
        // the sidebar's @Query — bound to mainContext — holding rows the other
        // context removed, and reading them then hits a use-after-free
        // (EXC_BAD_ACCESS in AlbumRecord.images / Query.wrappedValue). The
        // cross-context change propagation is also what surfaced the "context
        // instantiated on the main queue but used off it" warnings.
        Self.hydrate(catalog: catalog, into: container.mainContext)
        // Albums may have arrived (or gone) after the Photos monitor's last pass —
        // the launch sync runs alongside its first one — so it diffs again.
        NotificationCenter.default.post(name: .lumiVaultLibraryHydrated, object: self)
    }

    /// Whether SwiftData's image count disagrees with the catalog — a cheap proxy
    /// for "the store was lost or is stale". Keeps launch fast in the common case
    /// (counts match → no full hydration) while still repairing an empty/reset
    /// store even when catalog.json already agrees with iCloud.
    ///
    /// Compared against the number of records `hydrate` would actually produce —
    /// distinct *safe* SHAs — not the catalog's raw entry count. Those two differ
    /// for entirely ordinary catalogs: `ImageRecord.sha256` is
    /// `@Attribute(.unique)` and `hydrate` keys by sha, so one photo filed under
    /// two albums is 2 entries but 1 record. Entries `hydrate` rejects for unsafe
    /// path components are likewise never records. Comparing entries made this
    /// unsatisfiable in both cases, and a staleness check that can never be
    /// satisfied re-runs a full main-thread hydration on every sync tick — the
    /// hang 6dd8ad4 removed.
    ///
    /// Static and context-injected so it can be exercised against an in-memory
    /// ModelContainer; the instance wrappers above supply `mainContext`.
    @MainActor
    static func isHydrationStale(catalog: Catalog, context: ModelContext) -> Bool {
        let recordCount = (try? context.fetchCount(FetchDescriptor<ImageRecord>())) ?? 0
        if recordCount != hydratableAlbums(in: catalog).distinctSHACount { return true }

        // Counts matching is not proof the store is intact — the records can all be
        // there with their album memberships gone. That is the exact failure mode of
        // a lightweight migration that does not infer the `album` → `albums`
        // relationship: every record survives, every album empties, the counts still
        // agree, and hydration never runs to repair it. An image belonging to no
        // album is unreachable in the UI, so treating any orphan as staleness costs
        // one indexed count and turns a silent empty library into a self-repair.
        let orphanCount = (try? context.fetchCount(
            FetchDescriptor<ImageRecord>(predicate: #Predicate { $0.albums.isEmpty })
        )) ?? 0
        return orphanCount > 0
    }

    /// One album the catalog contributes to SwiftData, with its path components
    /// already validated and its images filtered to the safe ones.
    struct HydratableAlbum {
        let key: String
        let year: String
        let month: String
        let day: String
        let name: String
        let addedAt: Date
        let images: [CatalogImage]
    }

    /// The albums and images `hydrate` would upsert, in a deterministic order.
    struct HydrationPlan {
        let albums: [HydratableAlbum]
        /// Entries dropped because a path component would escape the album directory.
        let skippedCount: Int
        /// One SwiftData record exists per distinct sha, not per catalog entry.
        let distinctSHACount: Int
    }

    /// Flatten the catalog into the albums/images hydration will actually write.
    ///
    /// The nested containers are Dictionaries, so a raw walk visits albums in an
    /// unspecified order. That used to decide which album an image ended up in:
    /// while `ImageRecord.album` was to-one, an image listed under two albums
    /// landed in whichever the walk visited last, and sorting only made that
    /// arbitrary winner stable. The relationship is many-to-many now, so the
    /// image is filed under all of them and visit order no longer changes the
    /// result. Sorting is kept because deterministic insertion order still makes
    /// `AlbumRecord` creation and `primaryAlbum` reproducible across machines.
    ///
    /// Shared with `isHydrationStale` so the staleness check and the work it
    /// gates agree on exactly which entries are hydratable.
    nonisolated static func hydratableAlbums(in catalog: Catalog) -> HydrationPlan {
        var albums: [HydratableAlbum] = []
        var skippedCount = 0
        var distinctSHAs = Set<String>()

        for (year, yearData) in catalog.years {
            for (month, monthData) in yearData.months {
                for (day, dayData) in monthData.days {
                    for (albumName, catalogAlbum) in dayData.albums {
                        // Reject tampered catalog entries whose path keys would escape the
                        // album directory (path traversal). These keys are joined into
                        // filesystem paths by export/sync/delete/reconcile flows.
                        guard PathComponentValidation.isSafeAlbum(
                            year: year, month: month, day: day, albumName: albumName
                        ) else {
                            skippedCount += catalogAlbum.images.count
                            continue
                        }

                        // Skip images whose filename/par2 name would traverse out of
                        // the album directory.
                        var safeImages: [CatalogImage] = []
                        for catalogImage in catalogAlbum.images {
                            guard PathComponentValidation.isSafe(catalogImage.filename),
                                  catalogImage.par2Filename.isEmpty
                                    || PathComponentValidation.isSafe(catalogImage.par2Filename) else {
                                skippedCount += 1
                                continue
                            }
                            safeImages.append(catalogImage)
                            distinctSHAs.insert(catalogImage.sha256)
                        }

                        albums.append(HydratableAlbum(
                            key: "\(year)/\(month)/\(day)/\(albumName)",
                            year: year,
                            month: month,
                            day: day,
                            name: albumName,
                            addedAt: catalogAlbum.addedAt,
                            images: safeImages
                        ))
                    }
                }
            }
        }

        albums.sort { $0.key < $1.key }
        return HydrationPlan(
            albums: albums,
            skippedCount: skippedCount,
            distinctSHACount: distinctSHAs.count
        )
    }

    /// Upsert the catalog into SwiftData. Never deletes except via tombstones, so
    /// it is safe to re-run: local-only fields (storageLocations, perceptualHash,
    /// thumbnailState, phAssetLocalIdentifiers) on existing records are preserved.
    @MainActor
    static func hydrate(catalog: Catalog, into context: ModelContext) {
        // Batch-load both models once and match in memory. Fetching per image
        // inside the loop made hydration O(N²) — SwiftData evaluated the
        // #Predicate against every registered record for each lookup, which
        // showed up in Time Profiler as seconds-long main-thread hangs.
        var albumsByKey: [String: AlbumRecord] = [:]
        for album in (try? context.fetch(FetchDescriptor<AlbumRecord>())) ?? [] {
            albumsByKey["\(album.year)/\(album.month)/\(album.day)/\(album.name)"] = album
        }
        var imagesBySHA: [String: ImageRecord] = [:]
        for image in (try? context.fetch(FetchDescriptor<ImageRecord>())) ?? [] {
            imagesBySHA[image.sha256] = image
        }

        // Track what the (post-merge) catalog contains so tombstone-driven
        // deletions below never touch a path/sha the catalog still holds.
        var catalogAlbumKeys = Set<String>()
        var catalogSHAs = Set<String>()
        // Which albums the catalog files each sha under, so memberships it no longer
        // declares can be pruned below.
        var catalogAlbumKeysBySHA: [String: Set<String>] = [:]

        let plan = hydratableAlbums(in: catalog)
        let skippedCount = plan.skippedCount

        for catalogAlbum in plan.albums {
            catalogAlbumKeys.insert(catalogAlbum.key)
            let album: AlbumRecord
            if let existing = albumsByKey[catalogAlbum.key] {
                album = existing
            } else {
                album = AlbumRecord(
                    name: catalogAlbum.name,
                    year: catalogAlbum.year,
                    month: catalogAlbum.month,
                    day: catalogAlbum.day,
                    addedAt: catalogAlbum.addedAt
                )
                context.insert(album)
                albumsByKey[catalogAlbum.key] = album
            }

            for catalogImage in catalogAlbum.images {
                catalogSHAs.insert(catalogImage.sha256)
                catalogAlbumKeysBySHA[catalogImage.sha256, default: []].insert(catalogAlbum.key)
                let nonce = catalogImage.encryptionNonce.flatMap { Data(base64Encoded: $0) }
                let isEncrypted = catalogImage.encryptionAlgorithm != nil
                if let existing = imagesBySHA[catalogImage.sha256] {
                    // Assign only what differs. Every SwiftData setter marks the
                    // record dirty and notifies observers whether or not the value
                    // changed, so the unconditional writes made each sync save the
                    // whole library and re-render every view showing it.
                    assignIfChanged(\.filename, catalogImage.filename, on: existing)
                    assignIfChanged(\.sizeBytes, catalogImage.sizeBytes, on: existing)
                    assignIfChanged(\.par2Filename, catalogImage.par2Filename, on: existing)
                    // The catalog is authoritative for encryption, absent fields
                    // included: every released build writes them (encryption predates
                    // v1.0.0), so an entry without them describes a plaintext file —
                    // e.g. one deleted and re-imported with encryption off.
                    assignIfChanged(\.isEncrypted, isEncrypted, on: existing)
                    assignIfChanged(\.encryptionKeyId, catalogImage.encryptionKeyId, on: existing)
                    assignIfChanged(\.encryptionNonce, nonce, on: existing)
                    if let mediaTypeRaw = catalogImage.mediaType {
                        assignIfChanged(\.mediaTypeRaw, mediaTypeRaw, on: existing)
                    }
                    if let duration = catalogImage.durationSeconds {
                        assignIfChanged(\.durationSeconds, duration, on: existing)
                    }
                    // Add the membership for the album currently being hydrated.
                    // Under the old to-one relationship this was an assignment, so
                    // an image filed under several albums ended up in whichever one
                    // was hydrated last — every other album rendered it missing.
                    // Membership is additive now, so all of them are correct.
                    if !existing.albums.contains(where: { $0 === album }) {
                        existing.albums.append(album)
                    }
                } else {
                    let record = ImageRecord(
                        sha256: catalogImage.sha256,
                        filename: catalogImage.filename,
                        sizeBytes: catalogImage.sizeBytes,
                        par2Filename: catalogImage.par2Filename,
                        b2FileId: nil,   // set below, once its albums are known
                        addedAt: catalogAlbum.addedAt,
                        albums: [album],
                        isEncrypted: isEncrypted,
                        encryptionKeyId: catalogImage.encryptionKeyId,
                        encryptionNonce: nonce,
                        mediaType: catalogImage.mediaType.flatMap(MediaType.init(rawValue:)) ?? .image,
                        durationSeconds: catalogImage.durationSeconds
                    )
                    context.insert(record)
                    imagesBySHA[catalogImage.sha256] = record
                }
            }
        }

        // Prune memberships the merged catalog no longer declares.
        //
        // Adding memberships is not enough on its own: removing an image from one
        // album on another Mac produces a catalog that simply stops listing that
        // sha under that album — there is no tombstone for it, because the image
        // itself still exists elsewhere. Append-only hydration therefore left the
        // photo visible in the album it was removed from, forever, on every other
        // Mac. The old to-one `existing.album = album` assignment re-parented the
        // record and got this right by accident.
        //
        // Scoped to shas the catalog knows about: a record whose sha appears
        // nowhere in the catalog is a local import that has not been cataloged yet,
        // and pruning its membership would delete the album it was just filed into.
        for record in imagesBySHA.values {
            guard let declared = catalogAlbumKeysBySHA[record.sha256] else { continue }
            let undeclared: (AlbumRecord) -> Bool = { album in
                !declared.contains("\(album.year)/\(album.month)/\(album.day)/\(album.name)")
            }
            // `removeAll` writes the relationship back even when it removes nothing,
            // dirtying every record — only mutate when there is something to prune.
            if record.albums.contains(where: undeclared) {
                record.albums.removeAll(where: undeclared)
            }
        }

        // Each album's entry records its own album's B2 file; the record keeps its
        // primary album's (`libraryB2FileId`), now that its albums are settled.
        // Copied from whichever entry was read last, it could be another album's,
        // and deleting that album broke the photo's B2 loads everywhere else.
        let b2IdsBySHA = catalog.b2FileIdsByAlbum()
        for record in imagesBySHA.values where catalogAlbumKeysBySHA[record.sha256] != nil {
            assignIfChanged(\.b2FileId, record.libraryB2FileId(from: b2IdsBySHA[record.sha256] ?? [:]), on: record)
        }

        // Reflect deletions that arrived via merge: remove SwiftData records a
        // tombstone marks deleted, so a peer's deletion actually clears from the
        // sidebar/grid. Gated on the catalog no longer holding the item and on
        // the record predating the deletion, so an in-flight local import (a
        // fresh record not yet in the catalog) is never nuked.
        for tombstone in catalog.deletions ?? [] {
            if let sha = tombstone.sha256 {
                guard !catalogSHAs.contains(sha),
                      let record = imagesBySHA[sha],
                      record.addedAt <= tombstone.deletedAt else { continue }
                context.delete(record)
                imagesBySHA.removeValue(forKey: sha)
            } else {
                guard !catalogAlbumKeys.contains(tombstone.albumKey),
                      let album = albumsByKey[tombstone.albumKey],
                      album.addedAt <= tombstone.deletedAt else { continue }
                // Delete images that live only in this album; images re-parented
                // to a surviving album were already updated above.
                for image in album.images where !catalogSHAs.contains(image.sha256) {
                    context.delete(image)
                    imagesBySHA.removeValue(forKey: image.sha256)
                }
                context.delete(album)
                albumsByKey.removeValue(forKey: tombstone.albumKey)
            }
        }

        try? context.save()

        if skippedCount > 0 {
            Logger(subsystem: "app.lumivault", category: "sync").warning(
                "Skipped \(skippedCount, privacy: .public) catalog entr\(skippedCount == 1 ? "y" : "ies", privacy: .public) with unsafe path components during hydration."
            )
        }
    }

    /// Write `value` only when it differs from what the record holds.
    @MainActor
    private static func assignIfChanged<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<ImageRecord, Value>,
        _ value: Value,
        on record: ImageRecord
    ) {
        if record[keyPath: keyPath] != value {
            record[keyPath: keyPath] = value
        }
    }

    enum RestoreSource {
        case volume(URL)
        case b2(B2Credentials)
        case file(URL)
        /// iCloud's synced copy. The way back for an iCloud-only user whose local
        /// catalog went missing: syncing is refused while it is missing (with no
        /// local catalog, a sync to an empty iCloud would seed it with nothing).
        case iCloud
    }

    struct NoICloudCatalogError: LocalizedError {
        var errorDescription: String? {
            "iCloud has no LumiVault catalog to restore from. If this Mac was only just signed in to iCloud, it may not have received it yet — try again in a minute."
        }
    }

    // MARK: - Catalog Queries

    /// Aggregate image counts per album name from the current catalog.
    func catalogAlbumCounts() async -> [String: Int] {
        // Before the launch load the shared catalog is empty, and the Photos import
        // picker would show every album — archived ones included — as new.
        await waitUntilCatalogReady()
        return await catalogService.albumImageCounts()
    }

    /// Sync the settings document (import defaults, B2/encryption config, volume
    /// identities). Safe to call often — pushes only when the document content changed.
    /// Views call this after mutating state that lives outside UserDefaults (volumes).
    func syncSettings() async {
        let enabled = await MainActor.run {
            defaults.bool(forKey: "iCloudSyncEnabled")
        }
        guard enabled, isICloudAvailable else { return }

        let localVolumes = await MainActor.run { localVolumeIdentities() }
        do {
            try await settingsSyncService.sync(localVolumes: localVolumes)
        } catch {
            print("[SettingsSync] \(error.localizedDescription)")
        }
    }

    func startMonitoring() async {
        guard let service = syncService else { return }

        // [weak self] must be on the outer closure: an inner-only weak capture
        // conflicts with the outer closure's implicit strong capture of self,
        // which newer Swift toolchains reject outright.
        await service.startMonitoring { [weak self] in
            Task { @MainActor in
                await self?.performSync()
            }
        }
    }

    func stopMonitoring() async {
        await syncService?.stopMonitoring()
    }

    func onSyncToggleChanged(enabled: Bool) async {
        if enabled {
            if isICloudAvailable {
                // Monitoring first: the sync can wait a long time behind an import,
                // and the user may turn sync off meanwhile — that stops monitoring,
                // and starting it afterwards would leave it running while disabled.
                await startMonitoring()
                await performSync()
            } else {
                await MainActor.run { syncStatus = .error; lastError = "iCloud is not available" }
            }
        } else {
            await stopMonitoring()
            await MainActor.run { syncStatus = .disabled }
        }
    }

    // MARK: - Helpers

    /// One-time migration: relocate `catalog.json` and its `.sha256`/`.par2`/`.vol*.par2` sidecars
    /// from the legacy container path (`~/.lumivault/`) into the user-accessible library
    /// (`~/Pictures/LumiVault/`). No-op when an explicit `catalogPath` override is set, when the
    /// library already has a catalog, or when there's nothing to migrate.
    private func migrateLegacyCatalogIfNeeded() {
        StorageResolver.ensureLibraryExists()

        // Never run outside production. This *moves* `~/.lumivault/catalog.json` and its
        // `.sha256`/`.par2` sidecars into `libraryURL`, so with the library redirected it
        // becomes a relocator of real user data: on a machine that still holds a legacy
        // catalog, a test run would carry it into a throwaway directory that teardown
        // then deletes. Redirecting the library makes this path *more* dangerous, not
        // less, so the guard has to be here rather than implied by the redirect.
        guard Constants.Paths.resolvesProductionLibrary else { return }

        // An explicit override means the user chose where the catalog lives; never
        // move it out from under them.
        guard defaults.string(
            forKey: Constants.Paths.catalogPathDefaultsKey
        ) == nil else { return }

        Self.migrateCatalog(
            from: Constants.Paths.legacyContainerCatalogURL.deletingLastPathComponent(),
            to: Constants.Paths.libraryURL
        )
    }

    /// Move `catalog.json` and its `.sha256`/`.par2` recovery sidecars out of the
    /// sandbox container and into the user-accessible library. No-ops when the
    /// target already holds a catalog, so it can never clobber a newer one.
    ///
    /// Takes explicit directories rather than reading `Constants.Paths` so it can
    /// be exercised against temp directories.
    nonisolated static func migrateCatalog(from legacyDir: URL, to targetDir: URL) {
        let fm = FileManager.default
        let target = targetDir.appendingPathComponent("catalog.json")
        let legacy = legacyDir.appendingPathComponent("catalog.json")
        guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacy.path) else { return }

        let names = (try? fm.contentsOfDirectory(atPath: legacyDir.path)) ?? []
        for name in names where name == "catalog.json" || name.hasPrefix("catalog.json.") {
            let to = targetDir.appendingPathComponent(name)
            guard !fm.fileExists(atPath: to.path) else { continue }
            try? fm.moveItem(at: legacyDir.appendingPathComponent(name), to: to)
        }
    }

    /// Resolve all VolumeRecord bookmarks into VolumeSnapshot values.
    /// Must be called on MainActor (accesses SwiftData).
    private func resolveVolumeSnapshots() -> [VolumeSnapshot] {
        guard let container = modelContainer else { return [] }
        let context = ModelContext(container)
        guard let volumes = try? context.fetch(FetchDescriptor<VolumeRecord>()) else { return [] }

        return volumes.compactMap { volume in
            guard let url = try? BookmarkResolver.resolveAndAccess(volume.bookmarkData) else { return nil }
            return VolumeSnapshot(
                volumeID: volume.volumeID,
                label: volume.label,
                mountURL: url
            )
        }
    }

    /// This Mac's registered volumes as identities for the synced settings document.
    /// Must be called on MainActor (accesses SwiftData).
    private func localVolumeIdentities() -> [VolumeIdentity] {
        guard let container = modelContainer else { return [] }
        let context = ModelContext(container)
        // Order-independent: SyncedSettings.contentEquals compares each host's
        // volumes as a set, so the fetch order here doesn't affect whether a
        // push is triggered.
        guard let volumes = try? context.fetch(FetchDescriptor<VolumeRecord>()) else { return [] }
        return volumes.map { VolumeIdentity(volumeID: $0.volumeID, label: $0.label) }
    }

    private func loadB2Credentials() -> B2Credentials? {
        B2Credentials.load()
    }
}

extension Notification.Name {
    /// Posted after the library (SwiftData) is rebuilt from a catalog.
    static let lumiVaultLibraryHydrated = Notification.Name("LumiVaultLibraryHydrated")
}
