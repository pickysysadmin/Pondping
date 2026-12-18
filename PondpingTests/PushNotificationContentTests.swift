//
//  PushNotificationContentTests.swift
//  PondpingTests
//

import Foundation
import Testing
import UserNotifications
@testable import Pondping

/// Notification content rewriting (#12).
@Suite("Push notification content")
struct PushNotificationContentTests {

    let subscription = PushSample.subscription("alerts", displayName: "Home")
    let emoji = ["warning": "⚠️", "tada": "🎉"]

    private func content(_ message: MessageSnapshot, muted: Bool = false, badge: Int? = nil) -> PushNotificationContent {
        let subscription = PushSample.subscription(
            "alerts", id: subscription.id, displayName: "Home", isMuted: muted
        )
        return PushNotificationContent(message: message, subscription: subscription, badge: badge, emojiTable: emoji)
    }

    @Test("With a title, the topic moves to the subtitle")
    func titleAndSubtitle() {
        let message = PushSample.message(subscriptionID: subscription.id, title: "Disk full", body: "sda1 at 98%")
        let result = content(message)
        #expect(result.title == "Disk full")
        #expect(result.subtitle == "Home")
        #expect(result.body == "sda1 at 98%")
    }

    @Test("Without a title, the topic's name is the title")
    func topicAsTitle() {
        let result = content(PushSample.message(subscriptionID: subscription.id, title: "  "))
        #expect(result.title == "Home")
        #expect(result.subtitle == "")
    }

    @Test("Emoji tags go in front of the title; other tags don't")
    func emojiTags() {
        let message = PushSample.message(subscriptionID: subscription.id, title: "Backup", tags: ["warning", "nas", "tada"])
        #expect(content(message).title == "⚠️🎉 Backup")
    }

    @Test("Markdown is stripped to plain text")
    func stripsMarkdown() {
        let message = PushSample.message(
            subscriptionID: subscription.id,
            body: "# Build\n\n**Passed** in [CI](https://ci.example.com)",
            isMarkdown: true
        )
        #expect(content(message).body == "Build Passed in CI")
    }

    @Test("A plain body keeps its asterisks and underscores")
    func plainBodyUntouched() {
        let message = PushSample.message(subscriptionID: subscription.id, body: "file_name_*.log rotated")
        #expect(content(message).body == "file_name_*.log rotated")
    }

    @Test("A message that's only an attachment shows the file's name")
    func attachmentOnly() {
        let attachment = AttachmentSnapshot(name: "photo.jpg", type: "image/jpeg", size: 10, expires: nil, url: "https://ntfy.example.com/file/x.jpg", localPath: nil)
        let message = PushSample.message(subscriptionID: subscription.id, body: "", attachment: attachment)
        #expect(content(message).body == "📎 photo.jpg")
    }

    // THREAT-MODEL I11
    @Test("ntfy priorities map to interruption levels",
          arguments: [
            (1, UNNotificationInterruptionLevel.passive, false),
            (2, .passive, false),
            (3, .active, true),
            (4, .timeSensitive, true),
            (5, .timeSensitive, true),
          ])
    func priorities(_ priority: Int, _ level: UNNotificationInterruptionLevel, _ sound: Bool) {
        let result = content(PushSample.message(subscriptionID: subscription.id, priority: priority))
        #expect(result.interruptionLevel == level)
        #expect(result.playsSound == sound)
        #expect(result.relevanceScore == Double(priority) / 5)
    }

    // THREAT-MODEL I11
    @Test("A muted topic is passive and silent whatever the priority")
    func mutedIsQuiet() {
        let result = content(PushSample.message(subscriptionID: subscription.id, priority: 5), muted: true)
        #expect(result.interruptionLevel == .passive)
        #expect(!result.playsSound)
    }

    @Test("Applying it sets every field, the thread and the deep link's ids")
    func applies() {
        let message = PushSample.message(subscriptionID: subscription.id, title: "T", body: "B", priority: 4)
        let notification = UNMutableNotificationContent()
        notification.title = "Pondping"
        notification.body = "New message"
        notification.userInfo = ["hash": "h", "poll_id": "p"]
        content(message, badge: 7).apply(to: notification)

        #expect(notification.title == "T")
        #expect(notification.subtitle == "Home")
        #expect(notification.body == "B")
        #expect(notification.threadIdentifier == subscription.id.uuidString)
        #expect(notification.interruptionLevel == .timeSensitive)
        #expect(notification.sound != nil)
        #expect(notification.badge == 7)
        #expect(notification.userInfo["hash"] as? String == "h")
        #expect(notification.userInfo[PushNotificationContent.UserInfoKey.subscriptionID] as? String == subscription.id.uuidString)
        #expect(notification.userInfo[PushNotificationContent.UserInfoKey.messageID] as? String == message.ntfyID)
    }

    @Test("The badge counts unread messages outside muted topics")
    func badgeSkipsMuted() {
        let loud = UUID(), quiet = UUID()
        let counts = UnreadCounts(bySubscription: [loud: 3, quiet: 5], total: 8)
        #expect(counts.badgeCount(mutedSubscriptionIDs: [quiet]) == 3)
        #expect(counts.badgeCount(mutedSubscriptionIDs: []) == 8)
    }
}
