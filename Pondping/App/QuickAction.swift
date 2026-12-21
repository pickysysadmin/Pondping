//
//  QuickAction.swift
//  Pondping
//

#if !os(macOS)
import os
import UIKit

/// The Home Screen icon's touch-and-hold menu (#94). The raw values are the
/// item types in `Pondping-Info.plist`, where the menu is declared rather
/// than set at run time, so it's there before the first launch.
///
/// The system always opens the app for one of these. It has no background
/// form, unlike a notification's Mark as Read
/// (`docs/notes/55-icon-quick-action.md`).
enum QuickAction: String {
    case markAllRead = "ca.pickysysadmin.Pondping.markAllRead"

    /// Set by `PondpingApp`'s `init`, which runs before UIKit connects a
    /// scene, so an action that launched the app always finds it.
    static var perform: ((QuickAction) async -> Void)?
}

/// Only here for the quick actions, which SwiftUI has no scene-level
/// equivalent for. SwiftUI still owns the window and the rest of the scene's
/// life: `AppDelegate` names this class in the scene's configuration, and
/// SwiftUI forwards to it.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {

    /// The action that launched the app, or made a new scene for it. UIKit
    /// doesn't call `performActionFor` for that one.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let item = connectionOptions.shortcutItem else { return }
        Task { await Self.handle(item) }
    }

    /// The app was already running. The completion-handler form, called on the
    /// main actor, for the reason `NotificationRouter` gives (#25).
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        Task {
            completionHandler(await Self.handle(shortcutItem))
        }
    }

    /// False for a type this build doesn't know.
    @discardableResult
    private static func handle(_ item: UIApplicationShortcutItem) async -> Bool {
        guard let action = QuickAction(rawValue: item.type), let perform = QuickAction.perform else {
            RoutingLog.logger.notice("quick action: nothing to do")
            return false
        }
        await perform(action)
        RoutingLog.logger.notice("quick action: done")
        return true
    }
}
#endif
