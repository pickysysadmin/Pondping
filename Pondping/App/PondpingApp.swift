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
    @State private var environment = AppEnvironment()

    // The APNs token callbacks (#12). The delegate only forwards them, through
    // `PushTokenBroker`, so it holds no state of its own.
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(environment)
                // The whole theme setting (#9): the palette follows
                // `\.colorScheme`. Here rather than in `RootView`, because the
                // preference travels up to the window's host.
                .preferredColorScheme(environment.settings.theme.colorScheme)
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 800)
        #endif
        #if os(iOS)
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
            await environment.backgroundRefresh.run()
            await environment.backgroundRefresh.schedule()
        }
        #endif

        #if os(macOS)
        // ⌘, and the Pondping ▸ Settings… menu item, both for free, so the
        // sidebar draws no gear on macOS (#5, as in Pondscroll). A second scene
        // doesn't inherit the `WindowGroup`'s environment, so it's handed over.
        Settings {
            SettingsView()
                .environment(environment)
                .preferredColorScheme(environment.settings.theme.colorScheme)
                .frame(minWidth: 520, minHeight: 560)
        }
        #endif
    }
}
