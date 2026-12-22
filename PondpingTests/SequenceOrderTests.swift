//
//  SequenceOrderTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// An event applies to a sequence only if it's not older than what the row
/// already holds (#99), from the fourth security audit. Each test is named
/// after its finding. The order comes from the server's times, whichever path
/// delivers the event: a push, a poll, or the stream resuming.
@MainActor
@Suite("Sequence order")
struct SequenceOrderTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    /// Seconds after the fixtures' first message.
    private nonisolated static func at(_ seconds: Int) -> Int { 1_700_000_000 + seconds }
    private func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(Self.at(seconds))) }

    private func id(_ ntfyID: String) -> MessageID {
        MessageID(subscriptionID: alerts.id, ntfyID: ntfyID)
    }

    private func ids() async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id))).map(\.ntfyID))
    }

    /// The push path: the extension never moves the marker.
    @discardableResult
    private func push(_ message: NtfyMessage) async throws -> [MessageID] {
        try await store.upsert([message], subscriptionID: alerts.id, advancesSyncMarker: false).inserted
    }

    /// The sync path: a poll or the stream, which moves the marker.
    @discardableResult
    private func sync(_ messages: [NtfyMessage]) async throws -> [MessageID] {
        try await store.upsert(messages, subscriptionID: alerts.id, advancesSyncMarker: true).inserted
    }

    private func makeEngine(messagesPerTopic: Int = 10_000) -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            makeAPI: stub.factory, messagesPerTopic: messagesPerTopic
        )
    }

    // MARK: - Updates

    // THREAT-MODEL I6d
    @Test("F-7f8685f44c: a replayed older update doesn't roll the message back or mark it unread")
    func F_7f8685f44c_replayedUpdate() async throws {
        let older = ntfyEvent("m2", sequenceID: "s", time: Self.at(10), message: "firing")
        try await push(older)
        try await push(ntfyEvent("m3", sequenceID: "s", time: Self.at(20), message: "resolved"))
        try await store.setRead([id("m3")], true)

        #expect(try await push(older).isEmpty, "nothing new for the extension to show")
        #expect(try await sync([older]).isEmpty)

        let row = try #require(try await store.message(id: id("m3")))
        #expect(row.body == "resolved")
        #expect(row.isRead)
        #expect(try await ids() == ["m3"])
        #expect(try await store.pendingClears(limit: 10).map(\.sequenceID) == ["s"], "the queued clear stays")
        #expect(try await store.lastMessageID(for: alerts.id) == "m2", "a skipped message still moves the marker")
    }

    // THREAT-MODEL I6d
    @Test("X-e0161a2d87: a catch-up after a pushed update doesn't add the original as a second row",
          arguments: [0, 10])
    func X_e0161a2d87_originalAfterUpdate(updateDelay: Int) async throws {
        // At a delay of 0 both share a second, and the original still loses.
        let original = ntfyEvent("a", time: Self.at(0))
        let update = ntfyEvent("b", sequenceID: "a", time: Self.at(updateDelay))
        try await push(update)
        try await store.setRead([id("b")], true)

        #expect(try await sync([original, update]).isEmpty)

        #expect(try await ids() == ["b"])
        #expect(try await store.message(id: id("b"))?.isRead == true, "the original never replaced it")
        #expect(try await store.lastMessageID(for: alerts.id) == "b")
    }

    @Test("Updates in the same second still apply, the last to arrive winning (#99)")
    func sameSecondUpdates() async throws {
        try await sync([
            ntfyEvent("a"), ntfyEvent("b", sequenceID: "a", message: "50%"), ntfyEvent("c", sequenceID: "a", message: "100%"),
        ])

        #expect(try await ids() == ["c"])
        #expect(try await store.message(id: id("c"))?.body == "100%")
    }

    @Test("F-ef17750bfb: a large poll of updates looks its sequences up in batches", .timeLimit(.minutes(1)))
    func F_ef17750bfb_batchedLookups() async throws {
        // One fetch per message ran past the minute; batched, about 5 s.
        let count = 8_000
        try await sync((0..<count).map { ntfyEvent("a\($0)", sequenceID: "s\($0)") })
        try await sync((0..<count).map { ntfyEvent("b\($0)", sequenceID: "s\($0)", time: Self.at(10)) })

        #expect(try await store.messageCounts()[alerts.id] == count)
        #expect(try await store.message(id: id("b0")) != nil)
    }

    @Test("F-ef17750bfb: a long poll is stored in chunks, and a cancel stops between them",
          .timeLimit(.minutes(1)))
    func F_ef17750bfb_cancelsBetweenChunks() async throws {
        let count = SyncEngine.upsertChunk * 40
        let batch = (0..<count).map { ntfyEvent("m\($0)", time: Self.at($0)) }
        stub.pollHandler = { _ in batch }
        let engine = makeEngine(messagesPerTopic: count)

        let caller = Task { await engine.refreshUntilCancelled() }
        #expect(try await eventually(timeout: .seconds(20)) { try await !ids().isEmpty })
        caller.cancel()
        await caller.value

        let stored = try await ids().count
        #expect(stored > 0 && stored < count)
        #expect(stored.isMultiple(of: SyncEngine.upsertChunk))
        #expect(try await store.lastMessageID(for: alerts.id) == "m\(stored - 1)", "the next poll carries on from here")
    }

    // MARK: - Deletes and clears

    // THREAT-MODEL I6d
    @Test("X-53ef595877: a delete the stream replays leaves the message republished after it")
    func X_53ef595877_replayedDelete() async throws {
        let events = [
            ntfyEvent("d1", event: "message_delete", sequenceID: "s", time: Self.at(10)),
            ntfyEvent("m2", sequenceID: "s", time: Self.at(20)),
            ntfyEvent("x3", time: Self.at(200)),
        ]
        let first = [ntfyEvent("m1", sequenceID: "s")] + events
        stub.pollHandler = { _ in first }
        let engine = makeEngine()
        await engine.refresh()
        try await store.setRead([id("m2")], true)

        // The stream resumes from its own cursor, m1.
        stub.pollHandler = { _ in events }
        await engine.refresh()

        #expect(try await ids() == ["m2", "x3"])
        #expect(try await store.message(id: id("m2"))?.isRead == true)
    }

    // THREAT-MODEL I6d
    @Test("X-070a4f1124: a clear older than a pushed update doesn't mark the update read")
    func X_070a4f1124_replayedClear() async throws {
        let original = ntfyEvent("a", time: Self.at(0))
        let clear = ntfyEvent("c", event: "message_clear", sequenceID: "a", time: Self.at(10))
        let update = ntfyEvent("b", sequenceID: "a", time: Self.at(20))
        try await sync([original])
        try await store.setRead([id("a")], true)
        try await push(update)

        stub.pollHandler = { _ in [clear, update] }
        await makeEngine().refresh()

        #expect(try await store.message(id: id("b"))?.isRead == false)

        try await store.markRead(sequenceIDs: ["a"], clearedAt: date(30), subscriptionID: alerts.id)
        #expect(try await store.message(id: id("b"))?.isRead == true, "a clear of the update still works")
    }

    // THREAT-MODEL I6c
    @Test("X-35be865cb4: a late push doesn't bring back the newest message after its publisher deleted it")
    func X_35be865cb4_latePushAfterServerDelete() async throws {
        let message = ntfyEvent("m1")
        try await sync([message])
        try await store.deleteMessages(sequenceIDs: ["m1"], deletedAt: date(5), subscriptionID: alerts.id)

        #expect(try await push(message).isEmpty)
        #expect(try await ids().isEmpty)
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).isEmpty, "nothing to tell the server")

        try await push(ntfyEvent("m2", sequenceID: "m1", time: Self.at(5)))
        #expect(try await ids() == ["m2"], "one republished in the delete's own second is new")
    }

    @Test("A message published, deleted and republished in one second stays (#99)")
    func republishedInOneSecond() async throws {
        stub.pollHandler = { _ in
            [
                ntfyEvent("m1", sequenceID: "s"), ntfyEvent("d1", event: "message_delete", sequenceID: "s"),
                ntfyEvent("m2", sequenceID: "s"),
            ]
        }
        await makeEngine().refresh()

        #expect(try await ids() == ["m2"])
    }

    // MARK: - Queued server deletes

    private func makeSender(isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }) -> OutboxSender {
        OutboxSender.deleteSync(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            isEnabled: { true }, undoWindow: .seconds(10), now: { .distantFuture }, retryDelays: [], isHeld: isHeld
        )
    }

    // THREAT-MODEL I6d
    @Test("X-472e587e9f: an update stored after the reader's delete cancels the queued server delete")
    func X_472e587e9f_updateCancelsDelete() async throws {
        try await sync([ntfyEvent("a")])
        _ = try await store.deleteMessages([id("a")], sendsToServer: true)

        try await push(ntfyEvent("a"))
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).count == 1, "the deleted message itself doesn't")
        try await push(ntfyEvent("b", sequenceID: "a", time: Self.at(10)))
        await makeSender().send()

        #expect(stub.deletes.isEmpty)
        #expect(try await ids() == ["b"])
    }

    // THREAT-MODEL I6d
    @Test("An update to a message read and then deleted drops its queued clear too (#99)")
    func updateAfterDeleteDropsClear() async throws {
        try await sync([ntfyEvent("a")])
        try await store.setRead([id("a")], true)
        _ = try await store.deleteMessages([id("a")], sendsToServer: false)

        try await push(ntfyEvent("b", sequenceID: "a", time: Self.at(10)))

        #expect(try await store.pendingClears(limit: 10).isEmpty)
    }

    // THREAT-MODEL I6d
    @Test("X-472e587e9f: queued deletes wait for their server's catch-up, which can cancel them",
          .timeLimit(.minutes(1)))
    func X_472e587e9f_deletesWaitForCatchUp() async throws {
        try await sync([ntfyEvent("a"), ntfyEvent("other")])
        _ = try await store.deleteMessages([id("a"), id("other")], sendsToServer: true)
        stub.pollHandler = { _ in [ntfyEvent("b", sequenceID: "a", time: Self.at(10))] }
        let engine = makeEngine()
        let sender = makeSender { engine.isAwaitingCatchUp($0) }
        engine.didCatchUp = { Task { await sender.send() } }

        await engine.startLive()
        await sender.send()
        #expect(stub.deletes.isEmpty, "the server hasn't been caught up yet")

        stub.send(.connected)
        #expect(await eventually { !stub.deletes.isEmpty })
        await sender.send()

        #expect(stub.deletes.map(\.sequenceID) == ["other"], "the updated one was cancelled")
        #expect(try await ids() == ["b"])
        engine.stopLive()
    }

    @Test("Queued deletes don't wait for a server whose stream gave up, or while not live (#99)")
    func deletesStopWaiting() async throws {
        let engine = makeEngine()
        #expect(!engine.isAwaitingCatchUp(server.id))

        await engine.startLive()
        #expect(engine.isAwaitingCatchUp(server.id))
        stub.send(.failed(NtfyError.unauthorized(status: 401)))
        #expect(await eventually { !engine.isAwaitingCatchUp(server.id) })

        await engine.reconnect(serverID: server.id)
        #expect(engine.isAwaitingCatchUp(server.id))
        engine.stopLive()
        #expect(!engine.isAwaitingCatchUp(server.id))
    }

    // MARK: - Late arrivals

    @Test("F-46ee4dd2d3: a scheduled message delivered just behind a newer one is stored")
    func F_46ee4dd2d3_lateScheduled() async throws {
        try await sync([ntfyEvent("newer", time: Self.at(10))])

        try await sync([ntfyEvent("scheduled", time: Self.at(0))])

        #expect(try await ids() == ["newer", "scheduled"])
        #expect(try await store.lastMessageID(for: alerts.id) == "newer", "the marker doesn't go back")
    }

    // THREAT-MODEL I6c
    @Test("F-46ee4dd2d3: what was removed just behind the marker stays out")
    func F_46ee4dd2d3_removedStaysOut() async throws {
        let messages = [ntfyEvent("byHand"), ntfyEvent("cleared", time: Self.at(1)), ntfyEvent("onServer", time: Self.at(2))]
        try await sync(messages)
        _ = try await store.deleteMessages([id("byHand")], sendsToServer: false)
        // Moves the marker past the tombstone, but not by the allowance.
        try await sync([ntfyEvent("newest", time: Self.at(30))])
        try await store.setRead([id("cleared")], true)
        try await store.deleteAllRead()
        try await store.deleteMessages(sequenceIDs: ["onServer"], deletedAt: date(5), subscriptionID: alerts.id)

        for message in messages { try await push(message) }

        #expect(try await ids() == ["newest"])
    }

    // MARK: - Attachments

    @Test("F-f365bfed38: an update without a usable attachment drops the replaced message's",
          arguments: [nil, "https://ntfy.example.com/file/" + String(repeating: "x", count: 5_000)])
    func F_f365bfed38_attachmentCleared(newURL: String?) async throws {
        func message(_ id: String, at time: Date, url: String?) -> NtfyMessage {
            NtfyMessage(
                id: id, sequenceID: "s", time: time, topic: "alerts", message: id,
                attachment: url.map { NtfyAttachment(name: "photo.png", url: $0) }
            )
        }
        let url = "https://ntfy.example.com/file/a.png"
        try await push(message("a", at: date(0), url: url))
        try await store.setAttachmentLocalPath("files/a.png", id: id("a"), attachmentURL: url)

        try await push(message("b", at: date(10), url: newURL))

        let row = try #require(try await store.message(id: id("b")))
        #expect(row.attachment == nil)
    }
}
