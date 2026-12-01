//
//  DeliveredNotifications.swift
//  Pondping
//

import Foundation
import UserNotifications

/// Clears notifications whose message the reader has already read in the app
/// (#26). Without this, a message read in the list stayed on the lock screen
/// and in Notification Centre until it was swiped away by hand.
///
/// It goes one way only. Dismissing a notification doesn't mark its message
/// read: a swipe can mean "not now" as easily as "seen it", Mail and Messages
/// don't treat it as read, and the system reports single swipes but not every
/// way a notification leaves, so the unread count would follow the reader
/// only some of the time.
///
/// It reconciles rather than reacting to each read: whatever is delivered and
/// no longer unread goes. That covers opening a message, Mark as Read, mark
/// all read, a deleted topic and a retention prune with one check, and
/// catches up on whatever changed while the app wasn't running.
nonisolated enum DeliveredNotifications {

    /// A delivered notification, reduced to what the check needs.
    struct Delivered: Sendable, Equatable {
        let identifier: String
        /// Nil for one that doesn't name a stored message: the push health
        /// check's notice, or the generic notification the extension falls
        /// back to when it couldn't read the message.
        let messageID: MessageID?
    }

    /// The notifications to remove: those naming a message that's no longer
    /// stored-and-unread. The extension stores a message before it shows its
    /// notification, so "not stored" means deleted, pruned or replaced by an
    /// update, never "not stored yet". One that names no message is left
    /// alone, since there's nothing to say it's been read.
    static func stale(_ delivered: [Delivered], unread: Set<MessageID>) -> [String] {
        delivered.compactMap { notification in
            guard let id = notification.messageID, !unread.contains(id) else { return nil }
            return notification.identifier
        }
    }

    /// Removes the delivered notifications whose message has been read.
    /// Called with every badge update, which already follows every read-state
    /// change in the app.
    static func removeRead(messages: any MessageStore, center: UNUserNotificationCenter = .current()) async {
        let delivered = await center.deliveredNotifications().map { notification in
            Delivered(
                identifier: notification.request.identifier,
                messageID: NotificationRouter.messageID(in: notification.request.content.userInfo)
            )
        }
        let named = Set(delivered.compactMap(\.messageID))
        guard !named.isEmpty,
              let unread = try? await messages.unreadMessageIDs(among: named)
        else { return }
        let stale = stale(delivered, unread: unread)
        guard !stale.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: stale)
    }
}
