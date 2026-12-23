//
//  NotificationActions.swift
//  Pondping
//

import CryptoKit
import Foundation
import UserNotifications

/// The buttons on a Pondping notification (#13): Mark as Read, plus up to three
/// of the message's ntfy `view` actions.
///
/// Shared with the Notification Service Extension. A notification's buttons
/// come from its category, and categories are registered app-wide, not per
/// notification. So the extension registers one category per distinct set of
/// view-action labels, named after a hash of them, before it hands the
/// notification back. Two messages with the same buttons share a category, and
/// a button carries only its position: the response looks the message up in
/// the store and takes the action at that position, so no URL ever sits in a
/// category.
///
/// Only `view` actions get a button. An `http` action asks for confirmation in
/// the app first (`MessageDetailView`), `copy` would need the app in front
/// anyway, and `broadcast` is Android's.
nonisolated enum NotificationActions {

    /// Every notification the extension rewrites: Mark as Read only.
    static let messageCategory = "pondping.message"
    static let actionsCategoryPrefix = "pondping.message.actions."
    static let markReadIdentifier = "pondping.markRead"
    static let viewIdentifierPrefix = "pondping.view."

    /// ntfy allows three actions per message.
    static let maxViewActions = 3

    /// How many view-action categories are kept. Each one is a few labels, but
    /// they'd otherwise pile up for as long as the app is installed. A
    /// notification whose category has been dropped keeps its text and loses
    /// only its buttons.
    static let maxActionCategories = 50

    /// What a notification response asks for.
    enum Response: Equatable, Sendable {
        /// The notification itself was tapped.
        case open
        case markRead
        /// The message's `viewActions(_:)` at this position.
        case view(index: Int)
    }

    /// The actions a notification offers buttons for, in the message's order.
    static func viewActions(_ actions: [NtfyAction]) -> [NtfyAction] {
        Array(actions.lazy.filter { action in
            action.kind == .view && action.url.flatMap(URL.init(string:)) != nil
        }.prefix(maxViewActions))
    }

    static func categoryIdentifier(for actions: [NtfyAction]) -> String {
        let labels = viewActions(actions).map(\.label.text)
        guard !labels.isEmpty else { return messageCategory }
        // Each label goes in after its length. With a separator alone, a label
        // published as JSON could hold the separator, so ["A<sep>B", "C"] got
        // the category of ["A", "B", "C"] and another topic's buttons (#107).
        let encoded = labels.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(encoded.utf8))
        return actionsCategoryPrefix + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func response(actionIdentifier: String) -> Response? {
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier: return .open
        case markReadIdentifier: return .markRead
        default:
            guard actionIdentifier.hasPrefix(viewIdentifierPrefix),
                  let index = Int(actionIdentifier.dropFirst(viewIdentifierPrefix.count)),
                  (0..<maxViewActions).contains(index)
            else { return nil }
            return .view(index: index)
        }
    }

    // MARK: - Categories

    /// The category for a notification with these view-action labels.
    static func category(identifier: String, viewLabels: [String]) -> UNNotificationCategory {
        // No `.foreground`: marking read happens in the background, and the
        // notification goes away without opening the app.
        var actions = [
            UNNotificationAction(
                identifier: markReadIdentifier,
                title: "Mark as Read",
                options: [],
                icon: UNNotificationActionIcon(systemImageName: "envelope.open")
            )
        ]
        // A URL can only be opened from the front, so these bring the app up
        // first.
        for (index, label) in viewLabels.prefix(maxViewActions).enumerated() {
            actions.append(UNNotificationAction(
                identifier: viewIdentifierPrefix + String(index),
                title: label,
                options: [.foreground],
                icon: UNNotificationActionIcon(systemImageName: "arrow.up.right.square")
            ))
        }
        return UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [])
    }

    static var baseCategory: UNNotificationCategory {
        category(identifier: messageCategory, viewLabels: [])
    }

    /// The registered categories with `category` added. Pondping's other
    /// action categories are kept up to `maxActionCategories`.
    static func merging(_ category: UNNotificationCategory, into existing: Set<UNNotificationCategory>) -> Set<UNNotificationCategory> {
        var kept = existing.filter { $0.identifier != category.identifier }
        let actionCategories = kept.filter { $0.identifier.hasPrefix(actionsCategoryPrefix) }
        let excess = actionCategories.count - (maxActionCategories - 1)
        if excess > 0 {
            // A `Set` has no age order, so which ones go is arbitrary. Sorting
            // makes it at least deterministic.
            for old in actionCategories.sorted(by: { $0.identifier < $1.identifier }).prefix(excess) {
                kept.remove(old)
            }
        }
        kept.insert(category)
        return kept
    }

    /// Adds `category` to what's registered. The app registers the base
    /// category at launch; the extension registers an action category before
    /// handing back a notification that uses it.
    static func register(_ category: UNNotificationCategory, in center: UNUserNotificationCenter = .current()) async {
        let existing = await center.notificationCategories()
        if existing.contains(where: { $0.identifier == category.identifier }) { return }
        center.setNotificationCategories(merging(category, into: existing))
    }
}
