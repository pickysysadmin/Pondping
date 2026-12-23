//
//  TombstoneLifecycleTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// When a tombstone is written and when it may go (#84), from the third
/// security audit's findings F-c141321c79, F-e54ed3667a, X-614c0b6824 and
/// X-c4b55f3bb4. The rule they share: a message that isn't stored and is
/// older than the sync marker was removed on purpose, so `upsert` keeps it
/// out, and tombstones only have to cover what's at or after the marker.
@MainActor
@Suite("Tombstone lifecycle")
struct TombstoneLifecycleTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let alerts: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func id(_ ntfyID: String) -> MessageID {
        MessageID(subscriptionID: alerts.id, ntfyID: ntfyID)
    }

    private func ids() async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id))).map(\.ntfyID))
    }

    private func tombstoneCount(_ store: SwiftDataStore? = nil) throws -> Int {
        try ModelContext((store ?? self.store).modelContainer).fetchCount(FetchDescriptor<DeletedMessage>())
    }

    /// The push path: the extension never moves the marker.
    private func push(_ message: NtfyMessage) async throws {
        try await store.upsert([message], subscriptionID: alerts.id, advancesSyncMarker: false)
    }

    /// The sync path: a poll or the stream, which moves the marker.
    private func sync(_ messages: [NtfyMessage]) async throws {
        try await store.upsert(messages, subscriptionID: alerts.id, advancesSyncMarker: true)
    }

    // MARK: - F-c141321c79: the cap's tombstones

    // THREAT-MODEL G3
    @Test("F-c141321c79: a server repeating one time can't make the cap write tombstones")
    func F_c141321c79_capLeavesNone() async throws {
        // Every message in one second, so the marker never passes any of them.
        for round in 0..<3 {
            let batch = (0..<10).map { ntfyEvent("r\(round)-\($0)") }
            try await sync(batch)
            try await store.trim(subscriptionID: alerts.id, keeping: 5)
        }

        #expect(try await ids().count == 5)
        #expect(try tombstoneCount() == 0, "the reader deleted none of them")
    }

    // THREAT-MODEL G3
    @Test("F-c141321c79: retention and Delete All Read keep at most the ceiling, never a queued server delete")
    func F_c141321c79_ceiling() async throws {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory), alerted: nil,
            now: { TestDate.storeNow },
            tombstonesPerTopic: 4
        )
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let sub = try await store.addSubscription(topic: "alerts", serverID: server.id)
        try await store.upsert([ntfyEvent("queued")], subscriptionID: sub.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages([MessageID(subscriptionID: sub.id, ntfyID: "queued")], sendsToServer: true)

        // A stuck marker: every round arrives in the marker's second, is read,
        // and is cleared with Delete All Read.
        for round in 0..<3 {
            let batch = (0..<6).map { ntfyEvent("r\(round)-\($0)", time: 1_700_000_000 + round) }
            try await store.upsert(batch, subscriptionID: sub.id, advancesSyncMarker: false)
            try await store.setRead(batch.map { MessageID(subscriptionID: sub.id, ntfyID: $0.id) }, true)
            try await store.deleteAllRead()
        }

        let tombstones = try ModelContext(store.modelContainer).fetch(FetchDescriptor<DeletedMessage>())
        #expect(tombstones.count == 5, "the ceiling's 4, plus the queued server delete")
        #expect(tombstones.contains { $0.ntfyID == "queued" && $0.awaitsServerDelete })
        let kept = Set(tombstones.filter { !$0.awaitsServerDelete }.map(\.ntfyID))
        #expect(kept.allSatisfy { $0.hasPrefix("r2-") }, "the oldest messages' tombstones went first")
    }

    // MARK: - F-e54ed3667a: the tie pass in batches

    // THREAT-MODEL G3
    @Test("F-e54ed3667a: the cap's tie pass trims more ids than SQLite takes in one predicate")
    func F_e54ed3667a_wideTie() async throws {
        // SQLite's default ceiling on bound variables is 32,766.
        let flood = (0..<33_000).map { Sample.message(String(format: "w%05d", $0), at: TestDate.reference) }
        try await store.upsert(flood, subscriptionID: alerts.id, advancesSyncMarker: true)

        let removed = try await store.trim(subscriptionID: alerts.id, keeping: 10)

        #expect(removed.messageCount == 32_990)
        #expect(try await store.messageCounts()[alerts.id] == 10)
        #expect(try tombstoneCount() == 0)
    }

    // MARK: - X-614c0b6824: the stream's own cursor

    // THREAT-MODEL I6c
    @Test("X-614c0b6824: a deleted message the stream replays after its tombstone expired stays deleted")
    func X_614c0b6824_streamReplay() async throws {
        try await sync([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)])
        _ = try await store.deleteMessages([id("a2")], sendsToServer: false)
        // A pull-to-refresh while the stream is down moves the marker past a2,
        // which drops its tombstone.
        try await sync([ntfyEvent("a3", time: 1_700_000_200)])
        #expect(try tombstoneCount() == 0)

        // The stream reconnects from its own cursor, a1, and the server replays.
        try await sync([ntfyEvent("a2", time: 1_700_000_100), ntfyEvent("a3", time: 1_700_000_200)])

        #expect(try await ids() == ["a1", "a3"])
        #expect(try await store.unreadCounts().count(for: alerts.id) == 2)
    }

    // THREAT-MODEL I6c
    @Test("X-614c0b6824: a poll that falls back to the whole cache doesn't bring back what retention removed")
    func X_614c0b6824_wholeCache() async throws {
        let cache = [ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100), ntfyEvent("a3", time: 1_700_000_200)]
        // A server that has lost the marker's id answers with its whole cache.
        stub.pollHandler = { _ in cache }
        try await sync(cache)
        try await store.setRead([id("a1"), id("a2")], true)
        try await store.deleteAllRead()

        await SyncEngine(subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory)
            .refresh()

        #expect(try await ids() == ["a3"])
    }

    // MARK: - X-c4b55f3bb4: the extension's fetch by id

    // THREAT-MODEL I6c
    @Test("X-c4b55f3bb4: the extension's fetch doesn't bring back a message deleted, cleared or deleted on the server")
    func X_c4b55f3bb4_fetchByID() async throws {
        try await sync([
            ntfyEvent("byHand"), ntfyEvent("cleared", time: 1_700_000_010),
            ntfyEvent("onServer", time: 1_700_000_020), ntfyEvent("newest", time: 1_700_000_300),
        ])
        // By hand, then the marker moves on and the tombstone expires.
        _ = try await store.deleteMessages([id("byHand")], sendsToServer: false)
        try await sync([ntfyEvent("later", time: 1_700_000_400)])
        // Delete All Read, behind the marker, so no tombstone.
        try await store.setRead([id("cleared")], true)
        try await store.deleteAllRead()
        // A server's message_delete, which never writes one.
        try await store.deleteMessages(deletedAt: ["onServer": Date(timeIntervalSince1970: 1_700_000_030)], subscriptionID: alerts.id)
        #expect(try tombstoneCount() == 0)

        for late in [ntfyEvent("byHand"), ntfyEvent("cleared", time: 1_700_000_010), ntfyEvent("onServer", time: 1_700_000_020)] {
            try await push(late)
        }

        #expect(try await ids() == ["newest", "later"])
    }

    @Test("X-c4b55f3bb4: a push at or after the marker is still stored, including one in the marker's second")
    func X_c4b55f3bb4_newPushesStay() async throws {
        try await sync([ntfyEvent("a1", time: 1_700_000_100)])

        try await push(ntfyEvent("sameSecond", time: 1_700_000_100))
        try await push(ntfyEvent("newer", time: 1_700_000_200))

        #expect(try await ids() == ["a1", "sameSecond", "newer"])
    }

    @Test("X-c4b55f3bb4: a message from the future doesn't hold back what the server sends next (#116)")
    func X_c4b55f3bb4_futureMarker() async throws {
        // A server whose clock ran ahead; then it's put right.
        try await sync([ntfyEvent("ahead", time: 2_000_000_000)])

        let now = Int(TestDate.storeNow.timeIntervalSince1970)
        try await push(ntfyEvent("pushed", time: now))
        try await sync([ntfyEvent("polled", time: now + 1)])

        #expect(try await ids() == ["ahead", "pushed", "polled"])
    }
}
