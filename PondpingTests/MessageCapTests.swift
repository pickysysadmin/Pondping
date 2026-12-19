//
//  MessageCapTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The per-topic cap (#52), from security audit finding F-018cce404b: with
/// retention's default of Never, nothing bounded how many messages a
/// publisher could make the shared store keep, and search loaded every row in
/// scope. The cap is small here; the real one is
/// `RetentionRules.defaultMessagesPerTopic`.
@Suite("Per-topic message cap")
struct MessageCapTests {

    /// `count` messages a minute apart, `m0` oldest, with `read` marked read.
    private func seed(_ count: Int, read: [Int] = []) async throws -> (SwiftDataStore, SubscriptionSnapshot) {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(count), subscriptionID: sub.id, advancesSyncMarker: true)
        if !read.isEmpty {
            try await store.setRead(read.map { MessageID(subscriptionID: sub.id, ntfyID: "m\($0)") }, true)
        }
        return (store, sub)
    }

    private func ids(_ store: SwiftDataStore, _ sub: SubscriptionSnapshot) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(sub.id))).map(\.id.ntfyID))
    }

    private func names(_ range: ClosedRange<Int>) -> Set<String> {
        Set(range.map { "m\($0)" })
    }

    // THREAT-MODEL G3
    @Test("F-018cce404b: the cap is 10,000, and Never alone deletes nothing")
    func F_018cce404b_defaults() {
        #expect(RetentionRules.defaultMessagesPerTopic == 10_000)
        #expect(RetentionRules().messagesPerTopic == 10_000)
        #expect(RetentionRules().messageCutoff(overrideDays: nil, now: TestDate.reference) == nil)
    }

    // THREAT-MODEL G3
    @Test("F-018cce404b: over the cap, the oldest read messages go first")
    func F_018cce404b_readFirst() async throws {
        // m0…m4 unread and oldest, m5…m9 read.
        let (store, sub) = try await seed(10, read: Array(5...9))

        let removed = try await store.trim(subscriptionID: sub.id, keeping: 6)

        #expect(removed.messageCount == 4)
        #expect(try await ids(store, sub) == names(0...4).union(["m9"]))
    }

    // THREAT-MODEL G3
    @Test("F-018cce404b: when the read ones run out, the oldest unread go too")
    func F_018cce404b_unreadWhenNeeded() async throws {
        let (store, sub) = try await seed(10, read: [0, 1])

        let removed = try await store.trim(subscriptionID: sub.id, keeping: 5)

        #expect(removed.messageCount == 5)
        #expect(try await ids(store, sub) == names(5...9))
        #expect(try await store.unreadCounts().count(for: sub.id) == 5)
    }

    @Test("F-018cce404b: at or under the cap, nothing is touched")
    func F_018cce404b_underCap() async throws {
        let (store, sub) = try await seed(5)

        #expect(try await store.trim(subscriptionID: sub.id, keeping: 5) == RemovalResult())
        #expect(try await ids(store, sub) == names(0...4))
    }

    // THREAT-MODEL G3
    @Test("F-6cd1d9c628: messages sharing the boundary's second are trimmed by id down to the limit")
    func F_6cd1d9c628_ties() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let second = TestDate.reference
        let messages = (0..<6).map { Sample.message("t\($0)", at: second) }
            + [Sample.message("new", at: second.addingTimeInterval(60))]
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)

        let removed = try await store.trim(subscriptionID: sub.id, keeping: 3)

        #expect(removed.messageCount == 4)
        #expect(try await ids(store, sub) == ["t4", "t5", "new"], "oldest by (time, id) go first")
    }

    // THREAT-MODEL G3
    @Test("F-6cd1d9c628: a flood that gives every message one time is still capped, read ones first")
    func F_6cd1d9c628_sameTime() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let flood = (0..<20).map { Sample.message(String(format: "f%02d", $0), at: TestDate.reference) }
        try await store.upsert(flood, subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setRead(["f15", "f16", "f17"].map { MessageID(subscriptionID: sub.id, ntfyID: $0) }, true)

        let removed = try await store.trim(subscriptionID: sub.id, keeping: 15)

        #expect(removed.messageCount == 5)
        let kept = try await ids(store, sub)
        #expect(kept.count == 15)
        #expect(kept.isDisjoint(with: ["f15", "f16", "f17"]), "the read ones went before any unread one")
        #expect(kept == Set((2..<20).map { String(format: "f%02d", $0) }).subtracting(["f15", "f16", "f17"]))
    }

    // THREAT-MODEL G3
    @Test("F-018cce404b: prune applies the cap under Never with Keep Unread on, files included, per topic")
    func F_018cce404b_pruneUnderNever() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let other = try await store.addSubscription(topic: "quiet", serverID: sub.serverID)
        var flood = Sample.messages(8)
        flood[0] = Sample.message("m0", at: TestDate.reference,
                                  attachment: NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png"))
        try await store.upsert(flood, subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setAttachmentLocalPath("Attachments/x/m0/a.png", id: MessageID(subscriptionID: sub.id, ntfyID: "m0"))
        try await store.upsert(Sample.messages(2), subscriptionID: other.id, advancesSyncMarker: true)

        let removed = try await store.prune(
            RetentionRules(messages: .never, keepsUnread: true, messagesPerTopic: 5),
            now: TestDate.reference
        )

        #expect(removed == RemovalResult(messageCount: 3, attachmentLocalPaths: ["Attachments/x/m0/a.png"]))
        #expect(try await ids(store, sub) == names(3...7))
        #expect(try await ids(store, other) == names(0...1))
    }

    @Test("F-018cce404b: the last-read marker survives its message being trimmed")
    func F_018cce404b_lastRead() async throws {
        let (store, sub) = try await seed(10, read: Array(0...9))
        try await store.advanceLastRead(to: [MessageID(subscriptionID: sub.id, ntfyID: "m2")])
        let before = try await store.lastReadMarker(for: sub.id)

        try await store.trim(subscriptionID: sub.id, keeping: 5)

        #expect(before != nil)
        #expect(try await store.lastReadMarker(for: sub.id) == before)
    }

    // THREAT-MODEL G3
    @Test("F-018cce404b: search pages through chunks and stops at its limit")
    func F_018cce404b_searchChunks() async throws {
        let count = SwiftDataStore.searchChunkSize * 2 + 500
        let (store, _) = try await seed(count)

        let limited = try await store.messages(matching: MessageQuery(searchText: "Body", limit: 1_200))
        #expect(limited.map(\.id.ntfyID) == (count - 1_200..<count).reversed().map { "m\($0)" })

        let all = try await store.messages(matching: MessageQuery(searchText: "Body"))
        #expect(all.count == count)
        #expect(Set(all.map(\.id)).count == count)
    }
}

/// The sync side of the cap (#52).
@MainActor
@Suite("Per-topic message cap: sync")
struct MessageCapSyncTests {

    // THREAT-MODEL G3
    @Test("F-018cce404b: a poll that takes a topic past the cap trims it and hands the removal on")
    func F_018cce404b_syncTrims() async throws {
        let store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let stub = StubNtfyAPI()
        stub.pollHandler = { poll in
            poll.since == .all ? (0..<5).map { ntfyEvent("e\($0)", time: 1_700_000_000 + $0) } : []
        }
        var removed: [RemovalResult] = []
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            didRemove: { removed.append($0) },
            messagesPerTopic: 3
        )

        await engine.refresh()

        let stored = try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id)))
        #expect(Set(stored.map(\.id.ntfyID)) == ["e2", "e3", "e4"])
        #expect(removed == [RemovalResult(messageCount: 2)])
    }

    // THREAT-MODEL G3
    @Test("F-6cd1d9c628: a server that sends every message with the same time can't grow a topic past the cap")
    func F_6cd1d9c628_syncSameTime() async throws {
        let store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let stub = StubNtfyAPI()
        stub.pollHandler = { poll in
            poll.since == .all ? (0..<8).map { ntfyEvent("e\($0)", time: 1_700_000_000) } : []
        }
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            messagesPerTopic: 3
        )

        await engine.refresh()

        #expect(try await store.messageCounts()[alerts.id] == 3)
    }
}
