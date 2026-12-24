//
//  PushNotificationContent.swift
//  Pondping
//

import Foundation
import UserNotifications

/// What the Notification Service Extension turns the relay's generic "New
/// message" into (#12), as plain values so a unit test can check every field
/// without a `UNNotificationServiceExtension`.
///
/// Shared with the extension. `apply(to:)` is the only part that touches
/// UserNotifications.
nonisolated struct PushNotificationContent: Sendable, Equatable {

    /// Keys this app adds to the notification's `userInfo`, which a tap reads
    /// to open the message (#13).
    enum UserInfoKey {
        static let subscriptionID = "pondping_subscription_id"
        static let messageID = "pondping_message_id"
    }

    var title: String
    var subtitle: String
    var body: String
    /// One thread per topic, so Notification Centre groups a topic's messages
    /// together and a busy topic doesn't bury the others.
    var threadIdentifier: String
    var interruptionLevel: UNNotificationInterruptionLevel
    var playsSound: Bool
    /// Set only when `CriticalAlerts.volume` said yes (#15): the
    /// notification is `.critical` and plays the default critical sound at
    /// this volume.
    var criticalVolume: Float?
    /// 0 to 1, from the ntfy priority, so the summary puts urgent ones first.
    var relevanceScore: Double
    var badge: Int?
    var subscriptionID: UUID
    var messageID: String
    /// Mark as Read, plus the message's view actions (#13). The extension
    /// registers the category before it hands the notification back.
    var categoryIdentifier: String
    var viewActionLabels: [String]
    /// An earlier push for this message already got as far as its attachment,
    /// so the extension doesn't download it again (#126). Not part of the
    /// notification.
    var isRepeatedPush = false

    /// - Parameters:
    ///   - badge: the unread count for the app icon (ntfy-ios PR 24), or nil
    ///     to leave the badge alone.
    ///   - isRepeat: the message has alerted before or is already read, so
    ///     it's silent (#106).
    ///   - criticalVolume: from `CriticalAlerts.volume` (#15), never
    ///     computed here, so there's one place that decides. Nil, the
    ///     default, keeps the priority's own level.
    ///   - emojiTable: `EmojiTags.table`, injectable for tests.
    init(
        message: MessageSnapshot,
        subscription: SubscriptionSnapshot,
        badge: Int?,
        isRepeat: Bool = false,
        criticalVolume: Float? = nil,
        emojiTable: [String: String] = EmojiTags.table
    ) {
        let tags = EmojiTags.split(message.tags, table: emojiTable)
        let emoji = tags.emoji.isEmpty ? "" : tags.emoji + " "
        let topicName = subscription.displayName

        // With a title, the topic moves to the subtitle, so you can still tell
        // which feed it came from. Without one, the topic is the title, as in
        // ntfy's own apps.
        if let messageTitle = message.title?.trimmingCharacters(in: .whitespacesAndNewlines), !messageTitle.isEmpty {
            title = emoji + messageTitle
            subtitle = topicName
        } else {
            title = emoji + topicName
            subtitle = ""
        }
        body = Self.plainBody(message)
        threadIdentifier = subscription.id.uuidString

        (interruptionLevel, playsSound) = Self.level(
            priority: message.priority, isMuted: subscription.isMuted, isRepeat: isRepeat
        )
        self.criticalVolume = criticalVolume
        if criticalVolume != nil {
            interruptionLevel = .critical
            playsSound = true
        }
        relevanceScore = Double(min(max(message.priority, 1), 5)) / 5
        self.badge = badge
        subscriptionID = subscription.id
        messageID = message.ntfyID
        categoryIdentifier = NotificationActions.categoryIdentifier(for: message.actions)
        viewActionLabels = NotificationActions.viewActions(message.actions).map(\.label.text)
    }

    var category: UNNotificationCategory {
        NotificationActions.category(identifier: categoryIdentifier, viewLabels: viewActionLabels)
    }

    /// A notification is plain text, so a markdown body is reduced to its
    /// words with the same block walk as a list row's preview (#7). A plain
    /// body is left exactly as sent: stripping it would eat `*` and `_` the
    /// publisher meant literally.
    static func plainBody(_ message: MessageSnapshot) -> String {
        let text = message.isMarkdown
            ? MarkdownDocument.plainText(from: message.body)
            : message.body
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, let attachment = message.attachment {
            return "📎 \(attachment.name)"
        }
        return trimmed
    }

    /// ntfy's five priorities on iOS's levels. Priority alone never makes a
    /// notification critical: that takes the reader's opt-in and more, and
    /// it's `CriticalAlerts`' decision (#15), passed in as `criticalVolume`.
    ///
    /// - 1 (min) and 2 (low): passive and silent. They land in Notification
    ///   Centre without lighting the screen, as ntfy's Android app does.
    /// - 3 (default): active, with the default sound.
    /// - 4 (high) and 5 (max): time-sensitive, which breaks through a Focus
    ///   that allows it.
    ///
    /// A muted topic is always passive and silent. It isn't registered with
    /// the relay at all (`RelayTargets`), so this only covers a push that was
    /// already on its way when it was muted. A repeat is the same (#106).
    static func level(
        priority: Int, isMuted: Bool, isRepeat: Bool
    ) -> (UNNotificationInterruptionLevel, playsSound: Bool) {
        if isMuted || isRepeat { return (.passive, false) }
        switch priority {
        case ...2: return (.passive, false)
        case 3: return (.active, true)
        default: return (.timeSensitive, true)
        }
    }

    /// Makes the relay's generic "New message", which arrives with a sound,
    /// passive and silent. For a push that must stay quiet whose message
    /// couldn't be fetched (#106, F-ad3f18cb51).
    static func quieten(_ content: UNMutableNotificationContent) {
        content.interruptionLevel = .passive
        content.sound = nil
    }

    func apply(to content: UNMutableNotificationContent) {
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.threadIdentifier = threadIdentifier
        content.interruptionLevel = interruptionLevel
        content.relevanceScore = relevanceScore
        if let criticalVolume {
            content.sound = .defaultCriticalSound(withAudioVolume: criticalVolume)
        } else {
            content.sound = playsSound ? .default : nil
        }
        content.categoryIdentifier = categoryIdentifier
        if let badge { content.badge = NSNumber(value: badge) }
        var userInfo = content.userInfo
        userInfo[UserInfoKey.subscriptionID] = subscriptionID.uuidString
        userInfo[UserInfoKey.messageID] = messageID
        content.userInfo = userInfo
    }
}

nonisolated extension UnreadCounts {

    /// The app icon's badge (ntfy-ios PR 24, #12): unread messages in topics
    /// that aren't muted. A muted topic doesn't notify, so it shouldn't nag
    /// from the home screen either. Its unread count still shows in the
    /// sidebar.
    func badgeCount(mutedSubscriptionIDs: Set<UUID>) -> Int {
        bySubscription.reduce(0) { sum, entry in
            mutedSubscriptionIDs.contains(entry.key) ? sum : sum + entry.value
        }
    }
}
