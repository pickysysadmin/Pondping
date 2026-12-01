//
//  DeliveredNotificationsTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Reading a message in the app clears its notification (#26).
@Suite("Delivered notifications")
struct DeliveredNotificationsTests {

    static let topic = UUID()
    static func id(_ ntfyID: String) -> MessageID { MessageID(subscriptionID: topic, ntfyID: ntfyID) }

    @Test("A read or missing message's notification goes; an unread one's stays")
    func staleNotifications() {
        let delivered = [
            DeliveredNotifications.Delivered(identifier: "n-unread", messageID: Self.id("unread")),
            DeliveredNotifications.Delivered(identifier: "n-read", messageID: Self.id("read")),
            DeliveredNotifications.Delivered(identifier: "n-gone", messageID: Self.id("gone")),
        ]
        let stale = DeliveredNotifications.stale(delivered, unread: [Self.id("unread")])
        #expect(stale == ["n-read", "n-gone"])
    }

    @Test("A notification that names no message is left alone")
    func unnamedStays() {
        let delivered = [DeliveredNotifications.Delivered(identifier: "check", messageID: nil)]
        #expect(DeliveredNotifications.stale(delivered, unread: []).isEmpty)
    }

    @Test("The same ntfy id in another topic is a different message")
    func topicMatters() {
        let other = MessageID(subscriptionID: UUID(), ntfyID: "m")
        let delivered = [DeliveredNotifications.Delivered(identifier: "n", messageID: other)]
        #expect(DeliveredNotifications.stale(delivered, unread: [Self.id("m")]) == ["n"])
    }

    @Test("The store reports which of a set are stored and unread")
    func unreadAmong() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)
        let m0 = MessageID(subscriptionID: sub.id, ntfyID: "m0")
        let m1 = MessageID(subscriptionID: sub.id, ntfyID: "m1")
        let missing = MessageID(subscriptionID: sub.id, ntfyID: "nope")
        let otherTopic = MessageID(subscriptionID: UUID(), ntfyID: "m2")
        try await store.setRead(m0, true)

        let unread = try await store.unreadMessageIDs(among: [m0, m1, missing, otherTopic])
        #expect(unread == [m1])
    }
}
