import SwiftUI

struct GeneralSettingsView: View {
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @AppStorage("redundancyPercentage") private var redundancyPercentage = 10.0
    @AppStorage("thumbnailCacheLimit") private var thumbnailCacheLimit = 2.0 // GB
    @AppStorage("b2Enabled") private var b2Enabled = false
    @AppStorage("iCloudSyncEnabled") private var iCloudSyncEnabled = false
    @State private var isRestoring = false
    /// The restore is waiting for an import (or sync) to release the catalog.
    @State private var restoreWaiting = false
    @State private var restoreResult: RestoreResult?
    @State private var showingRebuildConfirmation = false
    @State private var showingStartFreshConfirmation = false
    /// `syncCoordinator.libraryIsEmpty`, read once per pause rather than on every
    /// render: it fetches from the store on the main thread.
    @State private var libraryIsEmpty = false
    /// What the progress label says while a restore or rebuild runs.
    @State private var restoreActivity = "Restoring..."

    var body: some View {
        Form {
            Section("Library") {
                // catalog.json and its recovery sidecars live in ~/Pictures/LumiVault, a
                // user-accessible folder reachable directly via the Pictures entitlement.
                // Images are archived to volumes/B2 and land here only via the explicit
                // no-storage fallback in the import flow.
                VStack(alignment: .leading, spacing: 3) {
                    Text("Location")
                        .font(Constants.Design.monoCaption2)
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 6) {
                        Image(systemName: catalogExists ? "checkmark.circle.fill" : "questionmark.circle")
                            .foregroundStyle(catalogExists ? Color.green : Color.secondary)
                        Text(libraryURL.path)
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .accessibilityIdentifier("general.resolvedPath")
                    }
                    Text(catalogExists
                        ? "Your catalog and its recovery files live here."
                        : syncCoordinator.isCatalogPaused
                            ? missingCatalogCaption
                            : "Empty for now — the catalog is created on your first import.")
                        .font(Constants.Design.monoCaption2)
                        .foregroundStyle(.tertiary)
                }

                HStack {
                    Spacer()
                    Button("Reveal in Finder") { revealInFinder() }
                        .accessibilityIdentifier("general.reveal")
                }
            }

            Section("Restore Catalog") {
                HStack(spacing: 12) {
                    Button("From File...") { restoreFromFile() }
                        .accessibilityIdentifier("general.restoreFile")
                    Button("From Volume...") { restoreFromVolume() }
                        .accessibilityIdentifier("general.restoreVolume")
                    if b2Enabled {
                        Button("From B2") { restoreFromB2() }
                            .accessibilityIdentifier("general.restoreB2")
                    }
                    if syncCoordinator.isICloudAvailable {
                        Button("From iCloud") { performRestore(.iCloud) }
                            .accessibilityIdentifier("general.restoreICloud")
                    }
                }
                .disabled(isRestoring)

                // catalog.json is missing (not damaged, not on an unplugged disk):
                // for someone with no backup, the library still lists what it held —
                // or, when it holds nothing, they can start fresh.
                if syncCoordinator.canRebuildCatalog {
                    if libraryIsEmpty {
                        Button("Start Fresh...") { showingStartFreshConfirmation = true }
                            .accessibilityIdentifier("general.startFresh")
                            .disabled(isRestoring)
                    } else {
                        Button("Rebuild from This Mac's Library...") { showingRebuildConfirmation = true }
                            .accessibilityIdentifier("general.rebuildCatalog")
                            .disabled(isRestoring)
                    }
                }

                if isRestoring {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text(restoreWaiting ? "Waiting for other catalog work to finish..." : restoreActivity)
                            .font(Constants.Design.monoCaption)
                    }
                }

                if let result = restoreResult {
                    HStack {
                        Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result.success ? .green : .red)
                        Text(result.message)
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(result.success ? Color.secondary : Color.red)
                    }
                }

                Text("Restore replaces your current catalog with a backup from an external volume, B2, iCloud, or a local file.")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.tertiary)
            }

            .confirmationDialog(
                "Rebuild the catalog from this Mac's library?",
                isPresented: $showingRebuildConfirmation
            ) {
                Button("Rebuild Catalog") { rebuildCatalog() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("""
                    catalog.json is missing. LumiVault will write a new one listing the albums \
                    and photos in this Mac's library. If you have a backup, restore it instead: \
                    it may hold albums this Mac never had. Your next change copies the rebuilt \
                    catalog to your volumes and B2, replacing the catalog backups there.
                    """)
            }
            .confirmationDialog(
                "Start fresh without the missing catalog?",
                isPresented: $showingStartFreshConfirmation
            ) {
                Button("Start Fresh", role: .destructive) { startFresh() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("""
                    catalog.json is missing and this Mac's library has no photos to rebuild \
                    it from. LumiVault will start over as on a first launch. If you have a \
                    backup, restore it instead: your first import copies the new catalog to \
                    your volumes and B2, replacing the catalog backups there.\(iCloudSyncEnabled
                        ? " With iCloud sync on, iCloud's catalog is merged back in."
                        : "")
                    """)
            }

            Section("Redundancy") {
                Slider(value: $redundancyPercentage, in: 5...30, step: 5) {
                    Text("Recovery data: \(Int(redundancyPercentage))%")
                }
            }

            Section("Cache") {
                Slider(value: $thumbnailCacheLimit, in: 0.5...10, step: 0.5) {
                    Text("Thumbnail cache limit: \(thumbnailCacheLimit, specifier: "%.1f") GB")
                }
            }
        }
        .formStyle(.grouped)
        .task(id: syncCoordinator.isCatalogPaused) {
            libraryIsEmpty = syncCoordinator.isCatalogPaused && syncCoordinator.libraryIsEmpty
        }
        .padding()
    }

    /// The user-accessible library folder (`~/Pictures/LumiVault`).
    private var libraryURL: URL {
        Constants.Paths.libraryURL
    }

    /// The catalog file the app actually reads and writes (inside the library by default).
    private var resolvedCatalogURL: URL {
        Constants.Paths.resolvedCatalogURL
    }

    private var catalogExists: Bool {
        FileManager.default.fileExists(atPath: resolvedCatalogURL.path)
    }

    /// Reveal the catalog in Finder if it exists, otherwise reveal the library folder
    /// (created on demand) so the user still lands in the right place.
    private func revealInFinder() {
        let fm = FileManager.default
        if fm.fileExists(atPath: resolvedCatalogURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([resolvedCatalogURL])
            return
        }
        try? fm.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([libraryURL])
    }

    private func restoreFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        panel.message = "Select a catalog.json backup"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performRestore(.file(url))
    }

    private func restoreFromVolume() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Select a volume containing catalog.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performRestore(.volume(url))
    }

    private func restoreFromB2() {
        guard let credentials = B2Credentials.load() else {
            restoreResult = RestoreResult(success: false, message: "B2 credentials not configured.")
            return
        }
        performRestore(.b2(credentials))
    }

    private func performRestore(_ source: SyncCoordinator.RestoreSource) {
        isRestoring = true
        restoreActivity = "Restoring..."
        restoreResult = nil

        Task {
            do {
                _ = try await syncCoordinator.restoreCatalog(from: source, onWait: { restoreWaiting = true })
                restoreResult = RestoreResult(success: true, message: "Catalog restored successfully")
            } catch {
                restoreResult = RestoreResult(success: false, message: error.localizedDescription)
            }
            restoreWaiting = false
            isRestoring = false
        }
    }

    private func rebuildCatalog() {
        isRestoring = true
        restoreActivity = "Rebuilding..."
        restoreResult = nil
        Task {
            do {
                let rebuilt = try await syncCoordinator.rebuildCatalogFromLibrary(onWait: { restoreWaiting = true })
                restoreResult = RestoreResult(success: true, message: rebuilt
                    ? "Catalog rebuilt from this Mac's library"
                    : "The catalog was restored or is back, so there was nothing to rebuild")
            } catch {
                restoreResult = RestoreResult(success: false, message: error.localizedDescription)
            }
            restoreWaiting = false
            isRestoring = false
        }
    }

    private func startFresh() {
        isRestoring = true
        restoreActivity = "Starting fresh..."
        restoreResult = nil
        Task {
            do {
                let started = try await syncCoordinator.startFreshWithoutCatalog(onWait: { restoreWaiting = true })
                restoreResult = RestoreResult(success: true, message: !started
                    ? "The catalog was restored or is back, so there was nothing to replace"
                    : iCloudSyncEnabled && syncCoordinator.isICloudAvailable
                        ? "Started fresh — iCloud's catalog is being merged back in"
                        : "Started fresh — your next import creates a new catalog")
            } catch {
                restoreResult = RestoreResult(success: false, message: error.localizedDescription)
            }
            restoreWaiting = false
            isRestoring = false
        }
    }

    /// What the Location caption says while a missing catalog has paused changes.
    private var missingCatalogCaption: String {
        if syncCoordinator.catalogDiskIsNotConnected {
            "The disk that holds catalog.json is not connected — reconnect it and relaunch."
        } else if syncCoordinator.canRebuildCatalog {
            libraryIsEmpty
                ? "catalog.json is missing — restore it from a backup, or start fresh below."
                : "catalog.json is missing — restore it from a backup, or rebuild it below."
        } else {
            "catalog.json is missing — restore it from a backup below."
        }
    }

    private struct RestoreResult {
        let success: Bool
        let message: String
    }
}
