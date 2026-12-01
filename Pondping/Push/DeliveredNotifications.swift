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

    /// Which message a delivered notification is about, and how sure that is.
    enum Source: Sendable, Equatable {
        /// The extension rewrote it, and it stores the message before it
        /// hands the notification back. A missing message has been deleted,
        /// pruned or replaced by an update, so its notification can go too.
        case rewritten(MessageID)
        /// The relay's own generic push, shown as is because the extension
        /// didn't finish: on the Mac, the system kills it for a slow start
        /// more often than not. Its `hash` and `poll_id` still name the
        /// message, but the app may not have fetched it yet, so this goes
        /// only once the message is stored and read.
        case relayOnly(MessageID)
    }

    /// A delivered notification, reduced to what the check needs.
    struct Delivered: Sendable, Equatable {
        let identifier: String
        /// Nil for one that names no stored subscription's message: the push
        /// health check's notice, or a push for a topic removed since.
        let source: Source?
    }

    /// The notifications to remove, given the read state of every stored
    /// message they name (`true` for read; a missing message has no entry).
    static func stale(_ delivered: [Delivered], readStates: [MessageID: Bool]) -> [String] {
        delivered.compactMap { notification in
            switch notification.source {
            case .rewritten(let id):
                // Missing counts as gone.
                readStates[id] ?? true ? notification.identifier : nil
            case .relayOnly(let id):
                // Missing counts as not fetched yet.
                readStates[id] ?? false ? notification.identifier : nil
            case nil:
                nil
            }
        }
    }

    /// The message a notification names: the ids the extension wrote in, or
    /// failing that, the relay payload's topic hash and poll id.
    static func source(of userInfo: [AnyHashable: Any], targets: RelayTargets) -> Source? {
        if let id = NotificationRouter.messageID(in: userInfo) { return .rewritten(id) }
        guard let payload = PushPayload(userInfo: userInfo),
              let target = targets.target(for: payload.hash)
        else { return nil }
        return .relayOnly(MessageID(subscriptionID: target.subscription.id, ntfyID: payload.pollID))
    }

    /// Removes the delivered notifications whose message has been read.
    /// Called with every badge update, which already follows every read-state
    /// change in the app.
    static func removeRead(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        center: UNUserNotificationCenter = .current()
    ) async {
        let notifications = await center.deliveredNotifications()
        guard !notifications.isEmpty,
              let servers = try? await subscriptions.servers(),
              let stored = try? await subscriptions.subscriptions()
        else { return }
        let targets = RelayTargets(servers: servers, subscriptions: stored)
        let delivered = notifications.map { notification in
            Delivered(
                identifier: notification.request.identifier,
                source: source(of: notification.request.content.userInfo, targets: targets)
            )
        }
        let named = Set(delivered.compactMap { notification -> MessageID? in
            switch notification.source {
            case .rewritten(let id), .relayOnly(let id): id
            case nil: nil
            }
        })
        guard !named.isEmpty,
              let readStates = try? await messages.readStates(of: named)
        else { return }
        let stale = stale(delivered, readStates: readStates)
        guard !stale.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: stale)
    }
}
