//
//  ReadSyncTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// Read sync (#28): the store's queue of clears, and `OutboxSender.readSync`
/// draining it against a scripted server.
@MainActor
@Suite("Read sync")
struct ReadSyncTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot
    let backups: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        backups = try await store.addSubscription(topic: "backups", serverID: server.id)
    }

    private func id(_ ntfyID: String, in subscription: SubscriptionSnapshot? = nil) -> MessageID {
        MessageID(subscriptionID: (subscription ?? alerts).id, ntfyID: ntfyID)
    }

    private func queued() async throws -> [String] {
        try await store.pendingClears(limit: 1000).map(\.sequenceID)
    }

    private func makeSender(enabled: @escaping @MainActor () -> Bool = { true }) -> OutboxSender {
        OutboxSender.readSync(
            subscriptions: store,
            messages: store,
            credentials: EphemeralCredentialStore(),
            makeAPI: stub.factory,
            isEnabled: enabled,
            retryDelays: [.seconds(3600)]
        )
    }

    // MARK: - The queue

    @Test("Reading a message queues one clear for its sequence, newest first")
    func readQueues() async throws {
        try await store.upsert(
            [ntfyEvent("a1", sequenceID: "s1"), ntfyEvent("a2", time: 1_700_000_100)],
            subscriptionID: alerts.id, advancesSyncMarker: true
        )

        try await store.setRead([id("a1"), id("a2")], true)
        try await store.setRead([id("a1")], true)

        #expect(try await queued() == ["a2", "s1"], "by sequence, once each, newest message first")
    }

    @Test("Marking it unread again before it's sent drops the clear")
    func unreadDrops() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1")], true)

        try await store.setRead([id("a1")], false)

        #expect(try await queued().isEmpty)
    }

    @Test("Mark all read queues a clear for every message it marks")
    func markAllQueues() async throws {
        try await store.upsert(Sample.messages(3), subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("m0")], true)
        try await store.removeAllPendingClears()

        try await store.markAllRead(in: .all, through: TestDate.reference.addingTimeInterval(3600))

        #expect(Set(try await queued()) == ["m1", "m2"], "m0 was already read")
    }

    @Test("A clear from the server marks read without queueing one back")
    func serverClearDoesNotEcho() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)

        try await store.markRead(clearedAt: ["s1": TestDate.reference], subscriptionID: alerts.id)

        #expect(try await store.message(id: id("a1"))?.isRead == true)
        #expect(try await queued().isEmpty)
    }

    @Test("An update to a read message drops its queued clear, which would clear the new content")
    func updateDrops() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1")], true)

        try await store.upsert([ntfyEvent("a2", sequenceID: "s1", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)

        #expect(try await queued().isEmpty)
    }

    @Test("Unsubscribing drops the topic's queued clears")
    func unsubscribeDrops() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("b1", in: backups)], true)

        try await store.deleteSubscription(id: alerts.id)

        #expect(try await queued() == ["b1"])
    }

    @Test("A store written by the first schema opens, and gains the queue")
    func migratesFromV1() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        do {
            let v1 = try ModelContainer(
                for: Schema(versionedSchema: PondpingSchemaV1.self),
                configurations: ModelConfiguration(url: file.url, cloudKitDatabase: .none)
            )
            let context = ModelContext(v1)
            let subscriptionID = UUID()
            context.insert(PondpingSchemaV3.Message(subscriptionID: subscriptionID, ntfyID: "old", time: TestDate.reference))
            try context.save()
        }

        let store = try file.makeStore()

        #expect(try await store.pendingClears(limit: 10).isEmpty)
        #expect(try await store.messageCounts().isEmpty, "no subscriptions, but the store opened")
    }

    // MARK: - The sender

    @Test("Each queued read is sent as a clear, and leaves the queue")
    func sends() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("b1", in: backups)], true)

        await makeSender().send()

        #expect(Set(stub.clears.map { "\($0.topic)/\($0.sequenceID)" }) == ["alerts/s1", "backups/b1"])
        #expect(try await queued().isEmpty)
    }

    @Test("More than one batch drains in one send")
    func drainsBatches() async throws {
        try await store.upsert(Sample.messages(OutboxSender.batchSize + 5), subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .all, through: .distantFuture)

        await makeSender().send()

        #expect(stub.clears.count == OutboxSender.batchSize + 5)
        #expect(stub.clears.first?.sequenceID == "m\(OutboxSender.batchSize + 4)", "newest first")
        #expect(try await queued().isEmpty)
    }

    @Test("Read-only credentials drop the topic's clears for the launch, without retrying")
    func refusedTopic() async throws {
        stub.clearHandler = { clear in
            if clear.topic == "alerts" { throw NtfyError.unauthorized(status: 403) }
        }
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("a2"), id("b1", in: backups)], true)
        let sender = makeSender()

        await sender.send()

        #expect(stub.clears.filter { $0.topic == "alerts" }.count == 1, "one refusal is enough")
        #expect(stub.clears.contains { $0.topic == "backups" }, "the other topic still syncs")
        #expect(try await queued().isEmpty)
        #expect(!sender.isRetryScheduled)
    }

    @Test("Terms not accepted keeps the clears for later, unlike read-only credentials (#145)")
    func termsNotAccepted() async throws {
        stub.clearHandler = { _ in throw NtfyError.termsNotAccepted }
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("a2")], true)
        let sender = makeSender()

        await sender.send()
        #expect(stub.clears.count == 1, "the server refuses every topic alike, so one is enough")
        #expect(try await queued().count == 2)
        #expect(sender.isRetryScheduled)

        stub.clearHandler = { _ in }
        await sender.send()
        #expect(try await queued().isEmpty)
    }

    @Test("A server without the clear route is skipped for the launch")
    func unsupportedServer() async throws {
        stub.clearHandler = { _ in throw NtfyError.httpFailure(status: 404) }
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("a2")], true)
        let sender = makeSender()

        await sender.send()
        try await store.upsert([ntfyEvent("a3", time: 1_700_000_200)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a3")], true)
        await sender.send()

        #expect(stub.clears.count == 1)
        #expect(try await queued().isEmpty)
    }

    @Test("A rate limit or no network keeps the queue and schedules a retry")
    func retriesLater() async throws {
        stub.clearHandler = { _ in throw NtfyError.httpFailure(status: 429) }
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1"), id("a2")], true)
        let sender = makeSender()

        await sender.send()

        #expect(stub.clears.count == 1, "stops at the first refusal rather than hammering the limit")
        #expect(try await queued() == ["a2", "a1"])
        #expect(sender.isRetryScheduled)

        stub.clearHandler = { _ in throw URLError(.notConnectedToInternet) }
        await sender.send()
        #expect(try await queued().count == 2)

        stub.clearHandler = { _ in }
        await sender.send()
        #expect(try await queued().isEmpty)
    }

    // THREAT-MODEL I6b
    @Test("F-975d6dd6ed: a server that never finishes answering a clear is deferred, and the others' clears still go",
          .timeLimit(.minutes(1)))
    func f_975d6dd6ed_slowServerDoesNotStallDrain() async throws {
        let hostile = try await store.addServer(try NtfyServerURL("https://hostile.example.com"), authKind: .none, usesRelay: true)
        let flood = try await store.addSubscription(topic: "flood", serverID: hostile.id)
        // Newer than anything else, so the hostile server's clears go first.
        let year3000 = 32_503_680_000
        try await store.upsert(
            (0..<3).map { ntfyEvent("h\($0)", topic: "flood", time: year3000 + $0) },
            subscriptionID: flood.id, advancesSyncMarker: true
        )
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .all, through: .distantFuture)
        stub.sendGate = { clear in
            if clear.server == "https://hostile.example.com" { try await Task.sleep(for: .seconds(3600)) }
        }
        let sender = OutboxSender.readSync(
            subscriptions: store,
            messages: store,
            credentials: EphemeralCredentialStore(),
            makeAPI: stub.factory,
            isEnabled: { true },
            retryDelays: [.seconds(3600)],
            sendDeadline: .milliseconds(300)
        )

        await sender.send()

        #expect(stub.clears.filter { $0.topic == "flood" }.count == 1, "one wait per drain, not one per row")
        #expect(stub.clears.contains(StubNtfyAPI.Clear(server: "https://ntfy.example.com", topic: "backups", sequenceID: "b1")))
        #expect(try await queued().count == 3, "the slow server's clears wait for the retry")
        #expect(sender.isRetryScheduled)
    }

    // THREAT-MODEL I6a
    @Test("F-95a04306b9: one server's retryable refusal, with far-future times, doesn't hold up another server's clears")
    func F_95a04306b9_otherServersStillSync() async throws {
        let hostile = try await store.addServer(try NtfyServerURL("https://hostile.example.com"), authKind: .none, usesRelay: true)
        let flood = try await store.addSubscription(topic: "flood", serverID: hostile.id)
        // More than a batch, all newer than anything else, so they fill
        // every fetch of a queue ordered newest first.
        let year3000 = 32_503_680_000
        let count = OutboxSender.batchSize + 5
        try await store.upsert(
            (0..<count).map { ntfyEvent("h\($0)", topic: "flood", time: year3000 + $0) },
            subscriptionID: flood.id, advancesSyncMarker: true
        )
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .all, through: .distantFuture)
        stub.clearHandler = { clear in
            if clear.server == "https://hostile.example.com" { throw NtfyError.httpFailure(status: 503) }
        }
        let sender = makeSender()

        await sender.send()

        #expect(stub.clears.filter { $0.topic == "flood" }.count == 1, "one try per drain, not one per row")
        #expect(stub.clears.contains(StubNtfyAPI.Clear(server: "https://ntfy.example.com", topic: "backups", sequenceID: "b1")))
        #expect(try await queued().count == count, "the refusing server's clears wait")
        #expect(sender.isRetryScheduled)

        stub.clearHandler = { _ in }
        await sender.send()
        #expect(try await queued().isEmpty)
    }

    @Test("Switched off, the queue is emptied without sending")
    func disabledPurges() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1")], true)

        await makeSender(enabled: { false }).send()

        #expect(stub.clears.isEmpty)
        #expect(try await queued().isEmpty)
    }
}
