import SwiftUI
import SwiftData
import AppKit

final class AppActivationDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct LumiVaultApp: App {
    let container: ModelContainer
    let encryptionService = EncryptionService()
    let thumbnailService = ThumbnailService()
    @NSApplicationDelegateAdaptor(AppActivationDelegate.self) private var appDelegate
    @State private var syncCoordinator: SyncCoordinator
    @State private var photosMonitor = PhotosLibraryMonitor()

    /// Set by the first `init`. SwiftUI keeps the first `@State` value if it ever
    /// re-creates the App struct, so a later coordinator would be a discard — and
    /// must not run launch work (a second catalog load, sync and monitor).
    private static var launchStarted = false

    init() {
        let container = SwiftDataContainer.create()
        self.container = container
        let coordinator = SyncCoordinator()
        coordinator.modelContainer = container
        _syncCoordinator = State(initialValue: coordinator)
        // Launch work starts here, not in a window's `.task`: the catalog gate
        // only opens once it has run, and a launch that restores no main window
        // (only Settings, say) would otherwise leave Restore and Sync waiting.
        // Each window's `.task` still calls `setup()` on the coordinator SwiftUI
        // kept; it runs once, so that is only a backstop.
        if !Self.launchStarted {
            Self.launchStarted = true
            Task { await coordinator.setup() }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .tint(Constants.Design.accentColor)
                .environment(syncCoordinator)
                .environment(photosMonitor)
                .environment(\.encryptionService, encryptionService)
                .environment(\.thumbnailService, thumbnailService)
                .task {
                    // Runs once however many windows open; later windows just wait.
                    await syncCoordinator.setup()
                    photosMonitor.start(modelContext: container.mainContext)
                }
        }
        .modelContainer(container)
        .defaultSize(width: 1440, height: 900)
        .windowResizability(.contentMinSize)
        .commands {
            ImportFromPhotosCommands()
            PhotosSyncCommands(photosMonitor: photosMonitor)
        }

        Settings {
            SettingsView()
                .environment(syncCoordinator)
                .environment(photosMonitor)
                .environment(\.encryptionService, encryptionService)
                .environment(\.thumbnailService, thumbnailService)
        }
        .modelContainer(container)
    }
}
