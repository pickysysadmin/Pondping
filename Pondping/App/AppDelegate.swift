//
//  AppDelegate.swift
//  Pondping
//

import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The APNs callbacks, which SwiftUI has no scene-level equivalent for (#12),
/// and the notification centre's delegate, installed at launch (#13).
///
/// The delegate is made by SwiftUI's adaptor, apart from `PondpingApp`'s
/// `AppEnvironment`, so the token goes through `PushTokenBroker` rather than
/// a reference to the environment. Either side can arrive first.
final class AppDelegate: NSObject {

    /// Registers with APNs. The token, or the failure, comes back to the
    /// delegate methods below.
    static func registerForRemoteNotifications() {
        #if os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #else
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }
}

#if os(macOS)
extension AppDelegate: NSApplicationDelegate {
    /// Before launch finishes, so a click on a notification that launched the
    /// app reaches the router (#13).
    func applicationWillFinishLaunching(_ notification: Notification) {
        NotificationRouter.shared.install()
    }

    /// Closing the window doesn't quit (#16). The hourly prune and the
    /// background refresh run on `NSBackgroundActivityScheduler`, which
    /// needs the process (#11, #13), and a `Window` scene on its own would
    /// otherwise quit with its window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushTokenBroker.shared.deliver(.token(deviceToken))
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushTokenBroker.shared.deliver(.failure(error.localizedDescription))
    }
}
#else
extension AppDelegate: UIApplicationDelegate {
    /// Before launch finishes, so a tap on a notification that launched the
    /// app reaches the router (#13).
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationRouter.shared.install()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushTokenBroker.shared.deliver(.token(deviceToken))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushTokenBroker.shared.deliver(.failure(error.localizedDescription))
    }
}
#endif

/// Hands APNs results from the delegate to whoever is listening, keeping the
/// latest one for a listener that attaches later.
final class PushTokenBroker {

    enum Event {
        case token(Data)
        case failure(String)
    }

    static let shared = PushTokenBroker()

    private var latest: Event?
    private var handler: ((Event) -> Void)?

    func deliver(_ event: Event) {
        latest = event
        handler?(event)
    }

    func listen(_ handler: @escaping (Event) -> Void) {
        self.handler = handler
        if let latest { handler(latest) }
    }
}
