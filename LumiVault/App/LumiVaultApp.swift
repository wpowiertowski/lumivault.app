import SwiftUI
import SwiftData
import AppKit

final class AppActivationDelegate: NSObject, NSApplicationDelegate {
    /// For the life of the app: finishes tips completed outside the purchase sheet.
    private var tipTransactions: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        tipTransactions = TipJar.listenForTransactions()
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

    /// The model container and coordinator, made once for the process. SwiftUI
    /// keeps the first `@State` value if it ever re-creates the App struct, so a
    /// container or coordinator made per `init` would split the app: views on a
    /// new container while the kept coordinator syncs and hydrates the old one.
    /// Launch work starts here too, not in a window's `.task`: the catalog gate
    /// opens only once it has run, and a launch that restores no main window
    /// (only Settings, say) would otherwise leave Restore and Sync waiting.
    private static let shared: (container: ModelContainer, coordinator: SyncCoordinator) = {
        let container = SwiftDataContainer.create()
        let coordinator = SyncCoordinator()
        coordinator.modelContainer = container
        Task { await coordinator.setup() }
        return (container, coordinator)
    }()

    init() {
        container = Self.shared.container
        _syncCoordinator = State(initialValue: Self.shared.coordinator)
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
