//
//  OutboxGateTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// A queued read clear or server delete goes out only once its topic is caught
/// up, and only if that exact row is still queued (#123). Named after the
/// fifth security audit's findings.
@MainActor
@Suite("Outbox gate")
struct OutboxGateTests {

    /// A clock, a sleep and a time asleep that only move when a test says so.
    private final class Time {
        var instant = ContinuousClock.now
        var asleep: Duration = .zero
        let retry = Gate()
    }

    /// Holds whoever waits until it's opened, once each.
    private actor Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { await withCheckedContinuation { waiting.append($0) } }
        var isWaiting: Bool { !waiting.isEmpty }
        /// False if nobody was waiting yet.
        func open() -> Bool {
            defer { waiting = [] }
            waiting.forEach { $0.resume() }
            return !waiting.isEmpty
        }
    }

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot
    let backups: SubscriptionSnapshot
    private let time = Time()

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        backups = try await store.addSubscription(topic: "backups", serverID: server.id)
    }

    // MARK: Helpers

    private nonisolated static let start = 1_700_000_000

    private func id(_ ntfyID: String, in topic: SubscriptionSnapshot? = nil) -> MessageID {
        MessageID(subscriptionID: (topic ?? alerts).id, ntfyID: ntfyID)
    }

    private func makeEngine(shortDeadline: Duration = SyncEngine.shortDeadline, serverTime: ServerTime = ServerTime()) -> SyncEngine {
        let time = time
        return SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            serverTime: serverTime, shortDeadline: shortDeadline,
            retryDelays: [.seconds(30)], sleep: { [retry = time.retry] _ in await retry.wait() },
            instant: { time.instant }, timeAsleep: { time.asleep }
        )
    }

    private func readSync(isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }) -> OutboxSender {
        OutboxSender.readSync(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            isEnabled: { true }, retryDelays: [], isHeld: isHeld
        )
    }

    private func deleteSync(isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }) -> OutboxSender {
        OutboxSender.deleteSync(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            isEnabled: { true }, undoWindow: .seconds(10), now: { .distantFuture }, retryDelays: [], isHeld: isHeld
        )
    }

    /// Both outboxes behind the engine's gate, as the app wires them. Returns
    /// what an undo timer, a retry or a tap does: asks both to send.
    private func connect(_ engine: SyncEngine) -> @MainActor () async -> Void {
        let reads = readSync { engine.holdsOutbox(of: $0) }
        let deletes = deleteSync { engine.holdsOutbox(of: $0) }
        engine.didCatchUp = {
            Task { await reads.send() }
            Task { await deletes.send() }
        }
        return {
            await reads.send()
            await deletes.send()
        }
    }

    /// Queues a clear for `<prefix>read` and a delete for `<prefix>gone`.
    private func queue(_ prefix: String = "", in topic: SubscriptionSnapshot? = nil) async throws {
        let topic = topic ?? alerts
        let (read, gone) = (prefix + "read", prefix + "gone")
        try await store.upsert(
            [read, gone].map { ntfyEvent($0, topic: topic.topic, time: Self.start) },
            subscriptionID: topic.id, advancesSyncMarker: true
        )
        try await store.setRead([id(read, in: topic)], true)
        _ = try await store.deleteMessages([id(gone, in: topic)], sendsToServer: true)
    }

    /// Everything sent, sorted.
    private var sent: [String] { (stub.clears + stub.deletes).map(\.sequenceID).sorted() }

    private func queued() async throws -> Set<String> {
        let clears = try await store.pendingClears(limit: 100)
        let deletes = try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 100)
        return Set((clears + deletes).map(\.sequenceID))
    }

    /// Updates to `queue()`'s two messages, for the server to have waiting.
    private nonisolated static let updates = [
        ntfyEvent("read2", sequenceID: "read", time: start + 10), ntfyEvent("gone2", sequenceID: "gone", time: start + 10),
    ]

    /// Live, connected and caught up.
    private func goLive(_ engine: SyncEngine) async {
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { !engine.holdsOutbox(of: alerts.id) && !engine.holdsOutbox(of: backups.id) })
    }

    // MARK: - The exact row

    // THREAT-MODEL I6d
    @Test("F-78988c5751: an update stored during a drain cancels a row the drain has already read", arguments: [false, true])
    func F_78988c5751_cancelledDuringDrain(isDelete: Bool) async throws {
        try await store.upsert(
            [ntfyEvent("s", time: Self.start), ntfyEvent("first", time: Self.start + 5)],
            subscriptionID: alerts.id, advancesSyncMarker: true
        )
        if isDelete {
            _ = try await store.deleteMessages([id("s"), id("first")], sendsToServer: true)
        } else {
            try await store.setRead([id("s"), id("first")], true)
        }
        let (store, alerts) = (store, alerts)
        stub.sendGate = { sent in
            guard sent.sequenceID == "first" else { return }
            try await store.upsert(
                [ntfyEvent("s2", sequenceID: "s", time: Self.start + 10)], subscriptionID: alerts.id, advancesSyncMarker: true
            )
        }

        await (isDelete ? deleteSync() : readSync()).send()

        #expect(sent == ["first"])
        #expect(try await store.message(id: id("s2"))?.isRead == false)
        #expect(try await queued().isEmpty)
    }

    /// The extension writes from its own process, which a second container
    /// stands in for. The app's may still hold the row as it was.
    // THREAT-MODEL I6d
    @Test("F-78988c5751: so does one the extension stores", arguments: [false, true])
    func F_78988c5751_cancelledByExtension(isDelete: Bool) async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let app = try file.makeStore()
        let server = try await app.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let topic = try await app.addSubscription(topic: "alerts", serverID: server.id)
        try await app.upsert([ntfyEvent("s", time: Self.start)], subscriptionID: topic.id, advancesSyncMarker: true)
        if isDelete {
            _ = try await app.deleteMessages([id("s", in: topic)], sendsToServer: true)
        } else {
            try await app.setRead([id("s", in: topic)], true)
        }
        let pending = isDelete
            ? try await app.pendingDeletes(deletedBefore: .distantFuture, limit: 10) : try await app.pendingClears(limit: 10)
        let item = try #require(pending.first)
        #expect(try await app.isQueued(item))

        try await file.makeStore().upsert(
            [ntfyEvent("s2", sequenceID: "s", time: Self.start + 10)], subscriptionID: topic.id, advancesSyncMarker: false
        )

        #expect(try await !app.isQueued(item))
    }

    // THREAT-MODEL I6d
    @Test("F-0d70171d93: finishing a sent row leaves a newer one for the same sequence queued", arguments: [false, true])
    func F_0d70171d93_newerRowStays(isDelete: Bool) async throws {
        try await store.upsert([ntfyEvent("s", time: Self.start)], subscriptionID: alerts.id, advancesSyncMarker: true)
        @Sendable func act(on ntfyID: String, _ store: SwiftDataStore, _ alerts: SubscriptionSnapshot) async throws {
            let id = MessageID(subscriptionID: alerts.id, ntfyID: ntfyID)
            if isDelete {
                _ = try await store.deleteMessages([id], sendsToServer: true)
            } else {
                try await store.setRead([id], true)
            }
        }
        try await act(on: "s", store, alerts)
        let (store, alerts, stub) = (store, alerts, stub)
        // While the first is on its way: an update, which the reader has
        // seen and reads, or deletes, as well.
        stub.sendGate = { _ in
            guard stub.clears.count + stub.deletes.count == 1 else { return }
            try await store.upsert(
                [ntfyEvent("s2", sequenceID: "s", time: Self.start + 10)], subscriptionID: alerts.id, advancesSyncMarker: true
            )
            try await act(on: "s2", store, alerts)
        }

        await (isDelete ? deleteSync() : readSync()).send()

        #expect(sent == ["s", "s"], "the second is the update's own")
        #expect(try await queued().isEmpty)
    }

    // THREAT-MODEL I6d
    @Test("A gap that begins during a drain holds the rows not sent yet (#123)")
    func gapDuringDrain() async throws {
        try await store.upsert(Sample.messages(3), subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .all, through: .distantFuture)
        let stub = stub

        await readSync(isHeld: { _ in !stub.clears.isEmpty }).send()

        #expect(sent == ["m2"])
        #expect(try await queued() == ["m0", "m1"])
    }

    // MARK: - Moments nothing used to hold

    // THREAT-MODEL I6d
    @Test("X-cea6776c8d: a dropped stream holds both outboxes until its reconnect has caught up", .timeLimit(.minutes(1)))
    func X_cea6776c8d_droppedStream() async throws {
        let engine = makeEngine()
        let send = connect(engine)
        await goLive(engine)

        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(60)))
        #expect(await eventually { engine.holdsOutbox(of: alerts.id) })
        try await queue()
        try await queue("b", in: backups)
        await send()
        #expect(sent.isEmpty)

        stub.pollHandler = { $0.topics == ["alerts"] ? Self.updates : [] }
        stub.send(.connected)
        #expect(await eventually { sent.count == 2 })
        await send()

        #expect(sent == ["bgone", "bread"], "the updates cancelled the others")
        #expect(try await store.message(id: id("read2"))?.isRead == false)
        #expect(try await store.message(id: id("gone2")) != nil)
        engine.stopLive()
    }

    // THREAT-MODEL I6d
    @Test("X-c5390f6139: a timer that ends while the app is away, or before its streams open, sends nothing",
          .timeLimit(.minutes(1)))
    func X_c5390f6139_timersWhileAway() async throws {
        let engine = makeEngine()
        let send = connect(engine)
        try await queue()
        await send()
        #expect(sent.isEmpty, "just launched")

        await goLive(engine)
        #expect(await eventually { sent == ["gone", "read"] })
        try await queue("x")
        engine.stopLive()
        await send()
        #expect(sent == ["gone", "read"], "away")

        await engine.startLive()
        await send()
        #expect(sent == ["gone", "read"], "back, with nothing fetched yet")
        engine.stopLive()
    }

    // THREAT-MODEL I6d
    @Test("F-aec9ed6f22: a background catch-up cut short sends only for the topics it finished", .timeLimit(.minutes(1)))
    func F_aec9ed6f22_cutShort() async throws {
        try await queue()
        try await queue("b", in: backups)
        let serverTime = ServerTime()
        let engine = makeEngine(shortDeadline: .milliseconds(300), serverTime: serverTime)
        let send = connect(engine)
        // Polled second, in the store's order.
        stub.pollGate = { if $0.topics == ["backups"] { try await Task.sleep(for: .seconds(3600)) } }

        await BackgroundRefresh(
            serverTime: serverTime, isTimeLimited: true, didEnd: { engine.backgroundRefreshDidEnd() },
            steps: [.stopping { await engine.refreshUntilCancelled() }, .stopping { await send() }]
        ).run()

        #expect(sent == ["gone", "read"])
        #expect(try await queued() == ["bgone", "bread"])
        await send()
        #expect(engine.holdsOutbox(of: alerts.id), "over")
    }

    @Test("A catch-up no stream follows counts for a short while only (#123)")
    func unstreamedCatchUpExpires() async throws {
        let engine = makeEngine()
        await engine.refresh()
        #expect(!engine.holdsOutbox(of: alerts.id))

        time.instant += SyncEngine.unstreamedLease
        #expect(engine.holdsOutbox(of: alerts.id))
    }

    // THREAT-MODEL I6d
    @Test("A Mac that slept with its streams open catches up again first (#123)", .timeLimit(.minutes(1)))
    func afterSleep() async throws {
        let engine = makeEngine()
        let send = connect(engine)
        await goLive(engine)
        try await queue()

        time.asleep = .seconds(3600)
        await send()
        #expect(sent.isEmpty)
        // The stream never noticed, so the engine opens a new one.
        #expect(await eventually { stub.streams.count == 2 })
        stub.pollHandler = { $0.topics == ["alerts"] ? [Self.updates[0]] : [] }
        stub.send(.connected)

        #expect(await eventually { sent == ["gone"] })
        await send()
        #expect(sent == ["gone"], "the update cancelled the clear")
        engine.stopLive()
    }

    // MARK: - What counts as caught up

    // THREAT-MODEL I6d
    @Test("A catch-up that began before the app left the front doesn't count (#123)", .timeLimit(.minutes(1)))
    func gapDuringCatchUp() async throws {
        let engine = makeEngine()
        let gate = Gate()
        stub.pollGate = { _ in await gate.wait() }
        await engine.startLive()
        let refresh = Task { await engine.refresh() }
        #expect(await eventually { stub.polls.count == 1 })

        engine.stopLive()
        stub.pollGate = { _ in }
        #expect(await gate.open())
        await refresh.value

        #expect(engine.holdsOutbox(of: alerts.id), "its poll may have been answered before the gap")
        #expect(!engine.holdsOutbox(of: backups.id), "polled after it")
    }

    @Test("A backlog longer than one catch-up holds its own topic only, and isn't polled on a timer (#123)",
          .timeLimit(.minutes(1)))
    func unfinishedBacklog() async throws {
        let engine = makeEngine()
        stub.pollHandler = { $0.topics == ["alerts"] ? [ntfyEvent("m\(UUID().uuidString.prefix(8))", time: Self.start)] : [] }
        stub.truncates = { $0.topics == ["alerts"] }
        await engine.startLive()
        stub.send(.connected)

        #expect(await eventually { !engine.holdsOutbox(of: backups.id) })
        #expect(engine.holdsOutbox(of: alerts.id))
        #expect(await !time.retry.open())
        engine.stopLive()
    }

    @Test("A poll that fails while the stream is up is tried again, or its topic would wait for days (#123)",
          .timeLimit(.minutes(1)))
    func failedPollIsRetried() async throws {
        let engine = makeEngine()
        _ = connect(engine)
        try await queue()
        try await queue("b", in: backups)
        stub.pollHandler = { _ in throw NtfyError.httpFailure(status: 429) }
        await engine.startLive()
        stub.send(.connected)

        // One failure after another, then an answer.
        #expect(await eventually { await time.retry.open() })
        #expect(engine.holdsOutbox(of: alerts.id) && sent.isEmpty)
        #expect(await eventually { stub.polls.count == 2 })
        stub.pollHandler = { _ in [] }
        #expect(await eventually { await time.retry.open() })

        #expect(await eventually { sent == ["bgone", "bread", "gone", "read"] })
        #expect(engine.state(for: server.id) == .live)
        engine.stopLive()
    }

    /// The stream's pass used to open only what it had settled itself, so a
    /// topic a refresh got to first kept the refresh's 30 s and was never
    /// polled again (#139). Whether those ran out before the pass ended or
    /// after makes no difference.
    @Test("F-d71aabb7a5: a topic a refresh settles during the stream's catch-up stays open once that fails",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func F_d71aabb7a5_settledByRefresh(leaseEndsFirst: Bool) async throws {
        let engine = makeEngine()
        let send = connect(engine)
        let gate = Gate()
        stub.pollGate = { _ in
            await gate.wait()
            throw NtfyError.httpFailure(status: 503)
        }
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { stub.polls.count == 1 })

        // The refresh finishes backups, and leaves alerts behind.
        stub.pollGate = { _ in }
        stub.truncates = { $0.topics == ["alerts"] }
        await engine.refresh()
        #expect(!engine.holdsOutbox(of: backups.id))
        if leaseEndsFirst {
            time.instant += SyncEngine.unstreamedLease
            #expect(engine.holdsOutbox(of: backups.id), "the stream isn't being read yet")
        }
        let polls = stub.polls.count
        // Fails on alerts, so the stream's own pass never gets to backups.
        #expect(await gate.open())
        // Waiting to retry alerts, so the pass is over.
        #expect(await eventually { await time.retry.isWaiting })
        time.instant += SyncEngine.unstreamedLease

        try await queue()
        try await queue("b", in: backups)
        await send()

        #expect(sent == ["bgone", "bread"], "alerts is still behind")
        #expect(engine.holdsOutbox(of: alerts.id))
        #expect(stub.polls.count == polls, "backups needed no other poll")
        #expect(engine.state(for: server.id) == .live)
        engine.stopLive()
    }

    @Test("A live message the store couldn't write closes its topic (#123)", .timeLimit(.minutes(1)))
    func failedWriteCloses() async throws {
        let engine = makeEngine()
        await goLive(engine)
        // Straight from the store, so the engine doesn't know, and the write fails.
        try await store.deleteSubscription(id: alerts.id)

        stub.send(.message(ntfyEvent("m1")))

        #expect(await eventually { engine.holdsOutbox(of: alerts.id) })
        #expect(!engine.holdsOutbox(of: backups.id))
        engine.stopLive()
    }

    // MARK: - Servers that can't be caught up

    @Test("A server that refuses the sign-in lets its rows go, and one that can't be reached keeps them (#99)",
          .timeLimit(.minutes(1)), arguments: [401, 404, 503])
    func refusedServer(status: Int) async throws {
        let engine = makeEngine()
        stub.pollHandler = { _ in throw status == 401 ? NtfyError.unauthorized(status: 401) : NtfyError.httpFailure(status: status) }
        await engine.refresh()
        #expect(engine.holdsOutbox(of: alerts.id) == (status != 401))
        #expect(engine.holdsOutbox(of: backups.id) == (status != 401), "not polled, but the refusal is the server's")

        await engine.startLive()
        #expect(engine.holdsOutbox(of: alerts.id))
        stub.send(.failed(status == 401 ? .unauthorized(status: 401) : .httpFailure(status: status)))
        #expect(await eventually { engine.state(for: server.id).isFailed })
        #expect(engine.holdsOutbox(of: alerts.id) == (status != 401))
        engine.stopLive()
        #expect(engine.holdsOutbox(of: alerts.id))
    }

    @Test("A topic refused with a 403 lets its own rows go, now and after a reconnect (#99)", .timeLimit(.minutes(1)))
    func refusedTopic() async throws {
        let engine = makeEngine()
        stub.pollHandler = { poll in
            if poll.topics == ["alerts"] { throw NtfyError.unauthorized(status: 403) }
            return []
        }
        await engine.refresh()
        #expect(engine.topicProblems[alerts.id] == .forbidden)
        #expect(!engine.holdsOutbox(of: alerts.id))

        // It isn't in the stream, so no catch-up there would let it go.
        await engine.startLive()
        #expect(!engine.holdsOutbox(of: alerts.id))
        #expect(engine.holdsOutbox(of: backups.id))
        stub.send(.connected)
        #expect(await eventually { !engine.holdsOutbox(of: backups.id) })

        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(1)))
        #expect(await eventually { engine.holdsOutbox(of: backups.id) })
        engine.stopLive()
    }

    @Test("A stored server whose address is now refused is never contacted, and its rows are dropped (#121)",
          .timeLimit(.minutes(1)))
    func unusableAddress() async throws {
        let engine = makeEngine()
        let send = connect(engine)
        try await queue()
        let context = ModelContext(store.modelContainer)
        for row in try context.fetch(FetchDescriptor<Server>()) { row.baseURL = "https://ntfy.example.com:99999" }
        try context.save()

        await engine.startLive()
        await send()

        #expect(try await queued().isEmpty)
        #expect(sent.isEmpty && stub.polls.isEmpty && stub.streams.isEmpty)
        engine.stopLive()
    }

    @Test("A topic added while live waits for its own catch-up, and a removed server's gate stays shut (#123)",
          .timeLimit(.minutes(1)))
    func addedAndRemoved() async throws {
        let engine = makeEngine()
        await goLive(engine)
        let added = try await store.addSubscription(topic: "added", serverID: server.id)
        #expect(engine.holdsOutbox(of: added.id))

        await engine.didSubscribe([added], serverID: server.id).value
        #expect(engine.holdsOutbox(of: added.id), "the new stream isn't connected")
        stub.send(.connected)
        #expect(await eventually { !engine.holdsOutbox(of: added.id) && !engine.holdsOutbox(of: alerts.id) })

        try await store.deleteServer(id: server.id)
        await engine.reconnect(serverID: server.id)
        #expect(engine.holdsOutbox(of: alerts.id))
        engine.stopLive()
    }
}
