import Foundation

actor SyncService {
    private let catalogService: CatalogService
    private nonisolated let containerID = Constants.Paths.iCloudContainer
    private let syncURL: URL
    private let usesICloud: Bool
    private var isMonitoring = false
    /// Serializes the read-merge-write critical sections of `sync()` and
    /// `pushToICloud()` against each other. `SyncService` is an actor, but its
    /// `await` points are reentrancy windows: without this lock a push from a
    /// local mutation could interleave mid-`sync()` and get clobbered by the
    /// stale merged bytes (e.g. resurrecting a just-deleted album).
    private let syncLock = AsyncSemaphore(count: 1)
    /// Where `sync()` saves the merged catalog locally. Injectable so unit
    /// tests never touch the real `~/Pictures/LumiVault/catalog.json`.
    private let localCatalogURL: URL
    /// Runs just before `sync()` saves a merge locally. For tests.
    private var beforeLocalSaveForTesting: (@Sendable () async -> Void)?
    func setBeforeLocalSaveForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeLocalSaveForTesting = hook
    }

    init(catalogService: CatalogService) {
        self.catalogService = catalogService
        self.localCatalogURL = Constants.Paths.resolvedCatalogURL

        if let iCloudURL = FileManager.default.url(
            forUbiquityContainerIdentifier: containerID
        )?.appendingPathComponent("catalog.json") {
            self.syncURL = iCloudURL
            self.usesICloud = true
        } else {
            #if DEBUG
            // Fall back to the local catalog location when iCloud is unavailable (e.g. no provisioning profile)
            self.syncURL = Constants.Paths.resolvedCatalogURL
            self.usesICloud = false
            #else
            // In release, set a dummy URL — isICloudAvailable will be false
            self.syncURL = URL(fileURLWithPath: "/dev/null")
            self.usesICloud = false
            #endif
        }
    }

    /// Test-only initializer that points at an explicit file URL and bypasses
    /// NSFileCoordinator. Lets unit tests exercise push/pull/merge against a temp
    /// directory without requiring an iCloud entitlement.
    init(catalogService: CatalogService, syncURL: URL) {
        self.catalogService = catalogService
        self.syncURL = syncURL
        self.usesICloud = false
        self.localCatalogURL = syncURL
            .deletingLastPathComponent()
            .appendingPathComponent("local-catalog.json")
    }

    var isICloudAvailable: Bool {
        usesICloud || isDebugFallbackAvailable
    }

    private var isDebugFallbackAvailable: Bool {
        #if DEBUG
        return !usesICloud
        #else
        return false
        #endif
    }

    // MARK: - Encoding

    // Catalog is nonisolated, so encode/decode run on this actor's executor —
    // a full-catalog encode used to hang the main thread for hundreds of ms.
    private func encodeCatalog(_ catalog: Catalog) throws -> Data {
        let encoder = JSONEncoder()
        // sortedKeys keeps the output deterministic so byte comparisons
        // ("did the merge change anything?") are meaningful. prettyPrinted
        // was dropped — it inflated encode time and file size for a
        // machine-consumed file.
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(catalog)
    }

    private func decodeCatalog(_ data: Data) throws -> Catalog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Catalog.self, from: data)
    }

    // MARK: - Push (local → sync target)

    func pushToICloud() async throws {
        guard isICloudAvailable else { throw SyncError.iCloudUnavailable }

        await syncLock.wait()
        defer { Task { await syncLock.signal() } }

        let catalog = await catalogService.currentCatalog()
        try writeSyncTarget(encodeCatalog(catalog))
    }

    private func writeSyncTarget(_ data: Data) throws {
        // Ensure parent directory exists
        let dir = syncURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if usesICloud {
            let coordinator = NSFileCoordinator()
            var coordinatorError: NSError?
            var writeError: Error?

            coordinator.coordinate(writingItemAt: syncURL, options: .forReplacing, error: &coordinatorError) { coordinatedURL in
                do {
                    try data.write(to: coordinatedURL, options: .atomic)
                } catch {
                    // Surface the inner write failure. Swallowing it (the old
                    // `try?`) let a disk-full / container error masquerade as a
                    // successful push, so the change was never retried.
                    writeError = error
                }
            }

            if let coordinatorError { throw coordinatorError }
            if let writeError { throw writeError }
        } else {
            try data.write(to: syncURL, options: .atomic)
        }
    }

    // MARK: - Pull (sync target → local)

    /// iCloud's catalog bytes; nil when this Mac sees no catalog in iCloud. Every
    /// caller treats nil as "seed iCloud with the local catalog", so anything else
    /// — a file that exists but cannot be read, a legacy `.icloud` placeholder
    /// still downloading — must not come back as nil: that overwrote iCloud's
    /// newer catalog with this Mac's. (Current iCloud Drive keeps an evicted file
    /// at its own name, and the coordinated read downloads it; a catalog whose
    /// metadata has not reached this Mac yet cannot be told from none at all.)
    /// `downloadTimeout` bounds the wait for a legacy placeholder: short for a
    /// sync, which holds the catalog session while it reads.
    private func readSyncTarget(downloadTimeout: Duration = .seconds(15)) async throws -> Data? {
        if usesICloud {
            // A copy iCloud has evicted from this Mac is only a placeholder until it
            // downloads; reading straight after asking for it found no file.
            try? FileManager.default.startDownloadingUbiquitousItem(at: syncURL)
            guard try await Self.waitForICloudDownload(of: syncURL, timeout: downloadTimeout) else { return nil }
        }

        guard FileManager.default.fileExists(atPath: syncURL.path) else { return nil }

        if usesICloud {
            let coordinator = NSFileCoordinator()
            var coordinatorError: NSError?
            var result: Result<Data, Error>?

            coordinator.coordinate(readingItemAt: syncURL, options: [], error: &coordinatorError) { coordinatedURL in
                result = Result { try Data(contentsOf: coordinatedURL) }
            }

            if let error = coordinatorError {
                throw error
            }
            return try result?.get()
        } else {
            return try Data(contentsOf: syncURL)
        }
    }

    /// iCloud's catalog as stored there, without merging — for restoring a local
    /// catalog that is missing. Nil when iCloud holds none.
    func readICloudCatalog() async throws -> Catalog? {
        guard isICloudAvailable else { throw SyncError.iCloudUnavailable }
        // A restore, asked for and waited on: worth a longer download.
        guard let data = try await readSyncTarget(downloadTimeout: .seconds(60)) else { return nil }
        do {
            return try decodeCatalog(data)
        } catch where Self.isNewerCatalogFormat(data) {
            throw SyncError.remoteCatalogUnsupported   // "update LumiVault", not a format error
        }
    }

    /// The newest catalog `version` this build reads.
    nonisolated static let newestReadableCatalogVersion = 1

    /// Catalog JSON that says it is a newer format than this build reads — the
    /// only evidence a catalog that fails to decode is not simply damaged.
    nonisolated static func isNewerCatalogFormat(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? Int else { return false }
        return version > newestReadableCatalogVersion
    }

    /// The placeholder iCloud leaves in place of a file it has evicted locally.
    nonisolated static func iCloudPlaceholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Wait until `url` is downloaded. True once it exists; false at once when
    /// neither it nor its iCloud placeholder exists (iCloud holds no such file).
    /// Throws `SyncError.downloadTimedOut` if the placeholder never resolves.
    nonisolated static func waitForICloudDownload(
        of url: URL,
        timeout: Duration = .seconds(60),
        pollInterval: Duration = .milliseconds(250)
    ) async throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }
        let placeholder = iCloudPlaceholderURL(for: url)
        guard fm.fileExists(atPath: placeholder.path) else { return false }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            if fm.fileExists(atPath: url.path) { return true }
            // Placeholder gone: downloaded between the two checks (then the file is
            // there now), or iCloud's copy was deleted meanwhile, not still coming.
            if !fm.fileExists(atPath: placeholder.path) { return fm.fileExists(atPath: url.path) }
        }
        throw SyncError.downloadTimedOut
    }

    func pullFromICloud() async throws -> Catalog? {
        guard isICloudAvailable else { throw SyncError.iCloudUnavailable }

        guard let data = try await readSyncTarget() else { return nil }
        let remote = try decodeCatalog(data)
        return await catalogService.merge(remote: remote)
    }

    // MARK: - Sync (pull, merge, push-if-changed)

    /// Pull-merge-push. Returns `true` when the merge actually changed the
    /// local catalog — i.e. content arrived from another Mac that the caller
    /// should re-hydrate SwiftData from. Format or timestamp churn that merges
    /// away reports `false`.
    ///
    /// Loop-freedom comes from `merge()` being idempotent and the push/hydrate
    /// decisions using semantic content comparison (`Catalog.contentEquals`)
    /// rather than raw bytes: re-reading our own push yields a merge that is
    /// content-equal to both sides, so nothing is written and no further sync
    /// is triggered.
    @discardableResult
    func sync() async throws -> Bool {
        guard isICloudAvailable else { throw SyncError.iCloudUnavailable }

        await syncLock.wait()
        defer { Task { await syncLock.signal() } }

        let localBefore = await catalogService.currentCatalog()
        // Whether catalog.json was there when the sync began. Reading iCloud can
        // take a while, and a catalog that went missing meanwhile (its folder
        // deleted, its disk ejected) must not be recreated by this sync's save.
        let localExisted = FileManager.default.fileExists(atPath: localCatalogURL.path)
        let remoteData = try await readSyncTarget()

        guard let remoteData else {
            // Nothing to seed iCloud with yet. A new Mac may simply not see iCloud's
            // catalog yet; writing its empty one there replaced the real catalog.
            if localBefore.years.isEmpty && (localBefore.deletions ?? []).isEmpty {
                return false
            }
            // No remote file yet — seed the sync target with the local catalog.
            try writeSyncTarget(encodeCatalog(localBefore))
            // Materialize catalog.json locally only on a fresh install (no file
            // yet). When it already exists it is byte-identical, so re-saving
            // it (re-encode + SHA-256 + PAR2) would be pure wasted work.
            if !FileManager.default.fileExists(atPath: localCatalogURL.path) {
                if localExisted { throw SyncError.localCatalogGone }
                try await catalogService.save(to: localCatalogURL)
            }
            return false
        }

        let remote: Catalog
        do {
            remote = try decodeCatalog(remoteData)
        } catch where Self.isNewerCatalogFormat(remoteData) {
            // Written by a newer version, not damaged. Callers must leave it alone
            // (a damaged file still throws the decoding error, and the first push
            // replaces it).
            throw SyncError.remoteCatalogUnsupported
        }
        let merged = await catalogService.merge(remote: remote)

        // Push when our merged view differs in content from what the target
        // holds. Semantic (not byte) comparison so formatting, key/array order,
        // or a peer's encoder version never masquerade as a real change.
        if !merged.contentEquals(remote) {
            try writeSyncTarget(encodeCatalog(merged))
        }

        // Re-hydrate + persist locally only when the merge changed local
        // content. The save regenerates the .sha256/.par2 sidecars, so it is
        // skipped for a no-op merge.
        let localChanged = !merged.contentEquals(localBefore)
        if localChanged {
            if let hook = beforeLocalSaveForTesting { await hook() }
            if localExisted, !FileManager.default.fileExists(atPath: localCatalogURL.path) {
                throw SyncError.localCatalogGone
            }
            try await catalogService.save(to: localCatalogURL)
        }
        return localChanged
    }

    // MARK: - NSMetadataQuery Monitoring

    func startMonitoring(onChange: @escaping @Sendable () -> Void) async {
        guard !isMonitoring else { return }

        if usesICloud {
            isMonitoring = true
            await MainActor.run {
                MetadataQueryHolder.shared.start(onChange: onChange)
            }
        }
        // No monitoring needed for local debug fallback
    }

    func stopMonitoring() async {
        guard isMonitoring else { return }
        isMonitoring = false

        await MainActor.run {
            MetadataQueryHolder.shared.stop()
        }
    }

    // MARK: - Errors

    enum SyncError: Error, LocalizedError {
        case iCloudUnavailable
        case downloadTimedOut
        case localCatalogGone
        case remoteCatalogUnsupported

        var errorDescription: String? {
            switch self {
            case .iCloudUnavailable: "iCloud is not available. Sign in to iCloud in System Settings."
            case .downloadTimedOut: "iCloud has not finished downloading the catalog yet. Check your connection and try again."
            case .remoteCatalogUnsupported: "iCloud's catalog was written by a newer version of LumiVault and cannot be read here. Update LumiVault on this Mac to keep syncing."
            case .localCatalogGone: "catalog.json went missing during the sync, so the sync did not recreate it. Catalog changes are paused: reconnect it and relaunch, or restore the catalog from a backup in Settings."
            }
        }
    }
}

// MARK: - MainActor query holder

/// Holds NSMetadataQuery on MainActor since it requires main thread access.
@MainActor
final class MetadataQueryHolder {
    static let shared = MetadataQueryHolder()
    private var query: NSMetadataQuery?
    private var debounceTask: Task<Void, Never>?

    func start(onChange: @escaping @Sendable () -> Void) {
        stop()

        let query = NSMetadataQuery()
        // settings.json shares the container and the same change-driven sync cycle.
        query.predicate = NSPredicate(
            format: "%K IN %@", NSMetadataItemFSNameKey, ["catalog.json", "settings.json"]
        )
        query.searchScopes = [NSMetadataQueryUbiquitousDataScope]

        NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidUpdate,
            object: query,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.debounceTask?.cancel()
                self?.debounceTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    onChange()
                }
            }
        }

        query.start()
        self.query = query
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        query?.stop()
        if let q = query {
            NotificationCenter.default.removeObserver(self, name: .NSMetadataQueryDidUpdate, object: q)
        }
        query = nil
    }
}
