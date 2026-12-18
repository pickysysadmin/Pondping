//
//  NotificationRouter.swift
//  Pondping
//

import Foundation
import os
import UserNotifications

/// Where a notification tap goes, step by step, from the delegate to the
/// pushed detail (#25). A cold-launch tap on a device landed on the topic and
/// not the message, and no simulator run reproduced it. Events and outcomes
/// only, never message content, and it stays on the device. Read it with
/// Console, filtered to the subsystem.
nonisolated enum RoutingLog {
    static let logger = Logger(subsystem: "ca.pickysysadmin.Pondping", category: "routing")
}

/// The notification centre's delegate (#13): what a tap, a button, or a push
/// arriving with the app in front does.
///
/// Set as the delegate from the app delegate's launch callback, because a tap
/// that launched the app is delivered right after it, before SwiftUI has run
/// a view's task. Like `PushTokenBroker`, it keeps what arrives until
/// `AppEnvironment` attaches its handler, which it does in its own `init`, so
/// a background launch for Mark as Read, which draws no window, is handled
/// too.
final class NotificationRouter: NSObject {

    /// What a notification response or presentation asks the app to do.
    enum Event: Equatable, Sendable {
        /// The notification was tapped: open the topic at this message.
        case open(MessageID)
        /// A relay push whose extension run didn't add Pondping's ids (it
        /// fell back to "New message"). The hash still names the topic.
        case openHash(String)
        case markRead(MessageID)
        /// One of the message's view actions, by its position among them.
        case view(MessageID, index: Int)

        /// The case's name, for `RoutingLog`.
        var kind: String {
            switch self {
            case .open: "open"
            case .openHash: "openHash"
            case .markRead: "markRead"
            case .view: "view"
            }
        }
    }

    static let shared = NotificationRouter()

    /// Handles one response. Awaited, so the system keeps a background launch
    /// alive until Mark as Read has written.
    private var handler: (@MainActor (Event) async -> Void)?
    private var pending: [Event] = []
    /// Asked about every push that arrives while the app is in front. True
    /// means it was the push health check's, which isn't shown.
    var isPushCheck: (@MainActor (String) -> Bool)?

    func listen(_ handler: @escaping @MainActor (Event) async -> Void) {
        self.handler = handler
        let waiting = pending
        pending = []
        Task {
            for event in waiting { await handler(event) }
        }
    }

    func deliver(_ event: Event) async {
        guard let handler else {
            // log-rule: `kind` is the event's case name, a fixed word.
            RoutingLog.logger.notice("router: \(event.kind, privacy: .public) kept until a handler attaches")
            pending.append(event)
            return
        }
        // log-rule: `kind` is the event's case name, a fixed word.
        RoutingLog.logger.notice("router: \(event.kind, privacy: .public) delivered")
        await handler(event)
    }

    /// Becomes the delegate and registers the base category. Called once, at
    /// launch.
    func install() {
        UNUserNotificationCenter.current().delegate = self
        Task { await NotificationActions.register(NotificationActions.baseCategory) }
    }

    // MARK: - Reading a notification

    /// The event a response stands for, or nil for one Pondping has nothing to
    /// do with (dismissing it, or a button from an older build).
    nonisolated static func event(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> Event? {
        guard let response = NotificationActions.response(actionIdentifier: actionIdentifier) else { return nil }
        guard let id = messageID(in: userInfo) else {
            // Only a tap makes sense without the message: there's nothing to
            // mark read or take an action from.
            if response == .open, let payload = PushPayload(userInfo: userInfo) {
                return .openHash(payload.hash)
            }
            return nil
        }
        switch response {
        case .open: return .open(id)
        case .markRead: return .markRead(id)
        case .view(let index): return .view(id, index: index)
        }
    }

    nonisolated static func messageID(in userInfo: [AnyHashable: Any]) -> MessageID? {
        guard let subscription = (userInfo[PushNotificationContent.UserInfoKey.subscriptionID] as? String).flatMap(UUID.init(uuidString:)),
              let ntfyID = userInfo[PushNotificationContent.UserInfoKey.messageID] as? String,
              !ntfyID.isEmpty
        else { return nil }
        return MessageID(subscriptionID: subscription, ntfyID: ntfyID)
    }
}

extension NotificationRouter: UNUserNotificationCenterDelegate {

    /// The completion-handler form, not `async`, and the handler is called on
    /// the main actor (#25). With the `async` form, the compiler's Objective-C
    /// thunk called the system's handler from the cooperative pool. UIKit
    /// updates the app's snapshot inside it, asserts it's on the main thread,
    /// and aborts. A tap that cold-launched the app crashed it every time, so
    /// tapping a notification only dismissed it.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let content = response.notification.request.content
        let event = Self.event(actionIdentifier: response.actionIdentifier, userInfo: content.userInfo)
        if case nil = event {
            RoutingLog.logger.notice("router: response with nothing to do")
        }
        Task { @MainActor in
            if let event { await deliver(event) }
            completionHandler()
        }
    }

    /// With the app in front, a push is still shown, as a banner and in
    /// Notification Centre: the reader may be in another topic, and the live
    /// stream only updates the list. The health check's own push is the one
    /// exception.
    ///
    /// The completion-handler form, called on the main actor, for the same
    /// reason as `didReceive` (#25).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        let hash = PushPayload(userInfo: notification.request.content.userInfo)?.hash
        Task { @MainActor in
            if let hash, isCheck(hash) {
                completionHandler([])
            } else {
                completionHandler([.banner, .list, .sound, .badge])
            }
        }
    }

    private func isCheck(_ hash: String) -> Bool {
        isPushCheck?(hash) ?? false
    }
}
