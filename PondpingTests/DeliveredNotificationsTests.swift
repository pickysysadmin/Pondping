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

    static func delivered(_ identifier: String, _ source: DeliveredNotifications.Source?) -> DeliveredNotifications.Delivered {
        DeliveredNotifications.Delivered(identifier: identifier, source: source)
    }

    @Test("A rewritten notification goes when its message is read or missing")
    func rewritten() {
        let delivered = [
            Self.delivered("unread", .rewritten(Self.id("unread"))),
            Self.delivered("read", .rewritten(Self.id("read"))),
            Self.delivered("gone", .rewritten(Self.id("gone"))),
        ]
        let stale = DeliveredNotifications.stale(delivered, readStates: [Self.id("unread"): false, Self.id("read"): true])
        #expect(stale == ["read", "gone"])
    }

    /// The Mac's extension is often killed before it stores the message, so
    /// a generic notification's message may not be fetched yet.
    @Test("A relay-only notification goes only once its message is stored and read")
    func relayOnly() {
        let delivered = [
            Self.delivered("unread", .relayOnly(Self.id("unread"))),
            Self.delivered("read", .relayOnly(Self.id("read"))),
            Self.delivered("unfetched", .relayOnly(Self.id("unfetched"))),
        ]
        let stale = DeliveredNotifications.stale(delivered, readStates: [Self.id("unread"): false, Self.id("read"): true])
        #expect(stale == ["read"])
    }

    @Test("A notification that names no message is left alone")
    func unnamedStays() {
        #expect(DeliveredNotifications.stale([Self.delivered("check", nil)], readStates: [:]).isEmpty)
    }

    @Test("The extension's ids win; the relay payload is the fallback")
    func sources() {
        let subscription = PushSample.subscription("alerts")
        let targets = RelayTargets(servers: [PushSample.server()], subscriptions: [subscription])
        let payload: [AnyHashable: Any] = ["hash": RelayTargetsTests.alertsHash, "poll_id": "abcDEF123456"]

        #expect(DeliveredNotifications.source(of: payload, targets: targets)
            == .relayOnly(MessageID(subscriptionID: subscription.id, ntfyID: "abcDEF123456")))

        var rewritten = payload
        rewritten[PushNotificationContent.UserInfoKey.subscriptionID] = subscription.id.uuidString
        rewritten[PushNotificationContent.UserInfoKey.messageID] = "storedID0001"
        #expect(DeliveredNotifications.source(of: rewritten, targets: targets)
            == .rewritten(MessageID(subscriptionID: subscription.id, ntfyID: "storedID0001")))

        // The health check's hash, or a removed topic's, matches nothing.
        let unknown: [AnyHashable: Any] = ["hash": String(repeating: "a", count: 64), "poll_id": "abcDEF123456"]
        #expect(DeliveredNotifications.source(of: unknown, targets: targets) == nil)
    }

    @Test("The store reports the read state of the stored messages it's asked about")
    func readStates() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)
        let m0 = MessageID(subscriptionID: sub.id, ntfyID: "m0")
        let m1 = MessageID(subscriptionID: sub.id, ntfyID: "m1")
        let missing = MessageID(subscriptionID: sub.id, ntfyID: "nope")
        let otherTopic = MessageID(subscriptionID: UUID(), ntfyID: "m2")
        try await store.setRead(m0, true)

        let states = try await store.readStates(of: [m0, m1, missing, otherTopic])
        #expect(states == [m0: true, m1: false])
    }
}
