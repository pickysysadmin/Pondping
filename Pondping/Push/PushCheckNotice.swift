//
//  PushCheckNotice.swift
//  Pondping
//

import Foundation
import UserNotifications

/// What the push health check's own notification says (#13), when it's shown
/// at all. While the app is in front it's swallowed (`NotificationRouter`).
/// If the reader locked the phone mid-check, the extension shows this instead
/// of the relay's "New message", which would look like a real message.
///
/// Shared with the Notification Service Extension.
nonisolated enum PushCheckNotice {

    static let title = "Instant push works"
    static let body = "This was Pondping's push check. Nothing was added to your topics."

    static func apply(to content: UNMutableNotificationContent) {
        content.title = title
        content.subtitle = ""
        content.body = body
        content.interruptionLevel = .passive
        content.sound = nil
        content.threadIdentifier = "pondping.pushCheck"
    }
}
