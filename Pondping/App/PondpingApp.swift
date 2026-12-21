//
//  PondpingApp.swift
//  Pondping
//

import SwiftUI

/// The app entry point.
///
/// Builds the one `AppEnvironment`, which owns the `ModelContainer` (#4). It's
/// passed down through the SwiftUI environment rather than installing the
/// container with `.modelContainer`, because views read through the store
/// protocols, never a `ModelContext`.
@main
struct PondpingApp: App {
    @State private var environment: AppEnvironment

    // The APNs token callbacks (#12). The delegate only forwards them, through
    // `PushTokenBroker`, so it holds no state of its own.
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    init() {
        let environment = AppEnvironment()
        _environment = State(initialValue: environment)
        #if os(macOS)
        // A login launch has no window to start them from (#21).
        AppDelegate.startServices = { Task { await environment.startServices() } }
        #else
        QuickAction.perform = { action in await environment.handle(action) }
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        // One window, not a `WindowGroup` (#16). Every window would share the
        // one `MessageListModel` in `AppEnvironment`, so a second window's
        // topic would move the first one's list. Per-window models weren't
        // cheap, so the Mac gets the one window, listed in the Window menu
        // and reopened from the Dock.
        Window(AppInfo.name, id: MainWindow.id) {
            root
        }
        .defaultSize(width: 1100, height: 800)
        // Up at every launch, whatever was restored. Under XCUITest about half
        // the Mac launches came up with no window at all (#9).
        .defaultLaunchBehavior(.presented)
        .commands {
            PondpingCommands(environment: environment)
        }

        // ⌘, and the Pondping ▸ Settings… menu item, both for free, so the
        // sidebar draws no gear on macOS (#5, as in Pondscroll). A second scene
        // doesn't inherit the `WindowGroup`'s environment, so it's handed over.
        // The stack is for Usage by Topic, pushed from the Usage section (#63).
        // Pondscroll's Settings pushes nothing, so there was nothing to copy.
        Settings {
            NavigationStack {
                SettingsView()
            }
            .environment(environment)
            .preferredColorScheme(environment.settings.theme.colorScheme)
            .frame(minWidth: 520, minHeight: 560)
        }

        // The unread count and the newest messages, when Settings turns it
        // on (#21).
        PondpingMenuBarExtra(environment: environment)
        #else
        WindowGroup {
            root
        }
        // An iPad with a keyboard shows the same menus (#16).
        .commands {
            PondpingCommands(environment: environment)
        }
        // Retention's background prune (#11). The identifier is listed in
        // `Pondping-Info.plist`. The next one is asked for at the end, as
        // well as whenever the app goes to the background.
        .backgroundTask(.processingTask(RetentionPruner.backgroundTaskIdentifier)) { [environment] in
            await environment.pruner.prune()
            await environment.pruner.scheduleBackgroundPrune()
        }
        // Catch-up while the app isn't open (#13): ntfy.sh topics get no
        // push, and relay topics get a safety net. Also in
        // `Pondping-Info.plist`.
        .backgroundTask(.appRefresh(BackgroundRefresh.taskIdentifier)) { [environment] in
            // The next one first: this one may be cut short (#89).
            await environment.backgroundRefresh.schedule()
            await environment.backgroundRefresh.run()
        }
        #endif
    }

    private var root: some View {
        RootView()
            .environment(environment)
            // The whole theme setting (#9): the palette follows
            // `\.colorScheme`. Here rather than in `RootView`, because the
            // preference travels up to the window's host.
            .preferredColorScheme(environment.settings.theme.colorScheme)
    }
}

#if os(macOS)
/// The Mac's one window (#16), and a way to bring it back from outside a
/// view. A notification clicked while the window is closed (the app keeps
/// running, `AppDelegate`) sets `AppEnvironment.openRequest`, which only a
/// window can act on.
enum MainWindow {
    static let id = "main"

    /// Captured from the menu bar's environment, the one SwiftUI value that
    /// lives as long as the app does and has `openWindow`.
    static var opener: OpenWindowAction?

    /// Opens the window, or brings it forward if it's open.
    ///
    /// Activates the app too (#21). A notification click activates it
    /// already, but the menu bar extra doesn't, and a login launch is hidden
    /// until something activates it. Without this the window opened behind
    /// the app in front.
    static func show() {
        NSApplication.shared.unhide(nil)
        NSApplication.shared.activate()
        opener?(id: id)
    }
}
#endif
