import CoreSpotlight
import SwiftUI
import UserNotifications

@main
struct OhanaApp: App {
    @State private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #else
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif

    init() {
        let app = AppModel()
        _app = State(initialValue: app)
        // The notification center's delegate: every notification (a push, a cook timer's) shows
        // while the app is open too, and a push's tap opens its page.
        PushNotifications.shared.start(app)
        // Today, for the pages that stay on screen past midnight.
        CurrentDay.shared.start()
        // The icon's number: again when the day changes, and the job after midnight (iOS).
        AppBadge.start(app)
        // Copies of knowledge originals a viewer left behind (the app quit while it was open).
        Task.detached(priority: .utility) { KnowledgeOriginal.sweepCopies() }
        // Apple Calendar syncs (Settings → Calendar), per device and family.
        AppleCalendarSync.shared.start(app)
        // The families' files in Finder and Files.
        FilesDomains.shared.start()
        #if os(macOS)
        // The assistant in the menu bar: a click away while the window is hidden or another app
        // is in front.
        MenuBarItem.shared.start(app)
        #endif
    }

    /// The main window's scene id (File ▸ New Window).
    static let mainWindow = "main"

    var body: some Scene {
        WindowGroup(id: Self.mainWindow) {
            RootView()
                .environment(app)
                .tint(.ohana)
                .onOpenURL { app.open($0) }
                // Server links (a notification's "open in Ohana") arrive as web browsing.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { app.open(url) }
                }
                // A recipe or document picked in Spotlight (`RecipeSpotlight`, `KnowledgeSpotlight`).
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return }
                    Task { await app.openSpotlightItem(id) }
                }
                .modifier(RecipeSpotlightUpdates(app: app))
                .modifier(FilesNotices())
                #if os(iOS)
                .modifier(KnowledgeSpotlightUpdates(app: app))
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified)
        #endif
        .commands { ShellCommands() }
        #if os(iOS)
        // Soon after midnight: the icon's number for the new day (`AppBadge`).
        .backgroundTask(.appRefresh(AppBadge.taskID)) {
            await AppBadge.runJob()
            await app.importInboxesInBackground()
        }
        #endif
        // Cook timers that finished while the app was away leave the Live Activity; what changed
        // while the app was open shows on the widgets.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                CurrentDay.shared.refresh()
                CookTimers.shared.refresh()
                AppleCalendarSync.shared.syncAllSoon()
                app.sendQueuedChanges()
                app.indexKnowledge()
                app.refreshBadge()
                FilesDomains.shared.becameActive()
            }
            if phase == .background, !app.isDemo { WidgetSync.reload() }
        }

        #if os(macOS)
        // The settings in a window of their own (⌘,), with a sidebar like the system's.
        Settings {
            SettingsWindow()
                .environment(app)
        }
        .defaultSize(width: 900, height: 680)
        .windowResizability(.contentMinSize)
        // The Settings scene's own style is the old preference panes' (the title on a row of its
        // own, the items centered under it): a toolbar twice as tall that pushed the sidebar down.
        .windowToolbarStyle(.unified)
        #endif
    }
}
