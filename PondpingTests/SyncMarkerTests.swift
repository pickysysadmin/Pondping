//
//  SyncMarkerTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The `since=` marker never passes a message that wasn't fetched, and a cut
/// poll always gets further (#100). Named after the fourth audit's findings.
@MainActor
@Suite("Sync marker")
struct SyncMarkerTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    nonisolated private static func at(_ seconds: Int) -> Int { 1_700_000_000 + seconds }

    private func makeEngine() -> SyncEngine {
        SyncEngine(subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory)
    }

    private func ids() async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id))).map(\.id.ntfyID))
    }

    private func marker() async throws -> String? {
        try await store.lastMessageID(for: alerts.id)
    }

    /// Answers from `backlog` as ntfy does, `pageSize` events at a time, with
    /// every answer but the last cut short.
    private func serve(_ backlog: [NtfyMessage], pageSize: Int) {
        let rest: @Sendable (NtfySince) -> ArraySlice<NtfyMessage> = { since in
            guard case .id(let id) = since, let index = backlog.firstIndex(where: { $0.id == id }) else { return backlog[...] }
            return backlog[(index + 1)...]
        }
        stub.pollHandler = { Array(rest($0.since).prefix(pageSize)) }
        stub.truncates = { rest($0.since).count > pageSize }
    }

    // MARK: - F-92e9f27c9e: a gap before live messages

    // THREAT-MODEL I6e
    @Test("F-92e9f27c9e: a cut poll is carried on until the backlog is complete")
    func F_92e9f27c9e_cutPollContinues() async throws {
        serve((1...5).map { ntfyEvent("m\($0)", time: Self.at($0)) }, pageSize: 2)

        await makeEngine().refresh()

        #expect(try await ids() == ["m1", "m2", "m3", "m4", "m5"])
        #expect(stub.polls.map(\.since) == [.all, .id("m2"), .id("m4")])
    }

    // THREAT-MODEL I6e
    @Test("F-92e9f27c9e: after a failed catch-up, a live message doesn't move the marker past the gap")
    func F_92e9f27c9e_failedCatchUp() async throws {
        try await store.upsert([ntfyEvent("old", time: Self.at(0))], subscriptionID: alerts.id, advancesSyncMarker: true)
        stub.pollHandler = { _ in throw URLError(.timedOut) }
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        stub.send(.message(ntfyEvent("live", time: Self.at(200))))
        #expect(try await eventually { try await ids() == ["old", "live"] })
        #expect(try await marker() == "old")

        // More than `lateArrivalAllowance` behind the live message, so it would
        // be refused if that one had moved the marker.
        serve([
            ntfyEvent("old", time: Self.at(0)),
            ntfyEvent("missed", time: Self.at(100)),
            ntfyEvent("live", time: Self.at(200)),
        ], pageSize: 10)
        await engine.refresh()
        #expect(try await ids() == ["old", "missed", "live"])

        // Caught up: live messages move the marker again.
        stub.send(.message(ntfyEvent("next", time: Self.at(300))))
        #expect(try await eventually { try await marker() == "next" })
    }

    // THREAT-MODEL I6e
    @Test("F-92e9f27c9e: a backlog longer than one catch-up holds the marker at what was fetched")
    func F_92e9f27c9e_backlogPastTheLimit() async throws {
        let count = SyncEngine.maxPollsPerCatchUp + 2
        serve((1...count).map { ntfyEvent("m\($0)", time: Self.at($0 * 100)) }, pageSize: 1)
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        stub.send(.message(ntfyEvent("live", time: Self.at(10_000))))
        #expect(try await eventually { try await ids().contains("live") })
        #expect(stub.polls.count == SyncEngine.maxPollsPerCatchUp)
        #expect(try await marker() == "m\(SyncEngine.maxPollsPerCatchUp)")

        await engine.refresh()
        #expect(try await ids() == Set((1...count).map { "m\($0)" } + ["live"]))
    }

    // THREAT-MODEL I6e
    @Test("A poll that drops part way keeps what it brought, and the next carries on from there (#114)")
    func partialPollIsKept() async throws {
        let backlog = (1...5).map { ntfyEvent("m\($0)", time: Self.at($0 * 100)) }
        serve(Array(backlog.prefix(4)), pageSize: 10)
        stub.pollBatchSize = 2
        stub.pollFailure = { _ in throw URLError(.networkConnectionLost) }
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        #expect(try await eventually { try await marker() == "m4" })

        // Still behind: the drop is no complete answer.
        stub.send(.message(ntfyEvent("live", time: Self.at(10_000))))
        #expect(try await eventually { try await ids().contains("live") })
        #expect(try await marker() == "m4")

        stub.pollFailure = { _ in }
        serve(backlog, pageSize: 10)
        await engine.refresh()
        #expect(stub.polls.last?.since == .id("m4"))
        #expect(try await ids() == ["m1", "m2", "m3", "m4", "m5", "live"])
    }

    @Test("F-92e9f27c9e: a reconnect polls a topic that is still behind, once")
    func F_92e9f27c9e_reconnectRetries() async throws {
        stub.pollHandler = { _ in throw URLError(.timedOut) }
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { stub.polls.count == 1 })

        serve([ntfyEvent("missed")], pageSize: 10)
        stub.send(.connected)
        #expect(try await eventually { try await ids() == ["missed"] })
        stub.send(.connected)
        stub.send(.message(ntfyEvent("live", time: Self.at(10))))
        #expect(try await eventually { try await marker() == "live" })
        #expect(stub.polls.count == 2)
    }

    // THREAT-MODEL I6e
    @Test("F-92e9f27c9e: a poll sent before the stream connected doesn't count as its catch-up",
          .timeLimit(.minutes(1)))
    func F_92e9f27c9e_pollFromBeforeTheStream() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        stub.pollGate = { [stub] _ in
            // The refresh's poll is held; the stream's own fails.
            guard stub.polls.count == 1 else { throw URLError(.timedOut) }
            for await _ in gate { break }
        }
        stub.pollHandler = { _ in [ntfyEvent("early", time: Self.at(0))] }
        let engine = makeEngine()
        let refresh = Task { await engine.refresh() }
        #expect(await eventually { stub.polls.count == 1 })
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { stub.polls.count == 2 })

        open.finish()
        await refresh.value
        #expect(try await marker() == "early")
        stub.send(.message(ntfyEvent("live", time: Self.at(200))))
        #expect(try await eventually { try await ids().contains("live") })
        #expect(try await marker() == "early")
    }

    // MARK: - X-d372aefb08: a cut poll of deletes and clears

    // THREAT-MODEL I6e
    @Test("X-d372aefb08: a run of deletes and clears longer than one catch-up is passed by the next")
    func X_d372aefb08_controlEventsAdvance() async throws {
        let limit = SyncEngine.maxPollsPerCatchUp
        let events = (1...(limit + 1)).map {
            ntfyEvent("c\($0)", event: $0.isMultiple(of: 2) ? "message_clear" : "message_delete", sequenceID: "s", time: Self.at($0))
        }
        serve(events + [ntfyEvent("after", time: Self.at(100))], pageSize: 1)
        let engine = makeEngine()

        await engine.refresh()
        #expect(try await marker() == "c\(limit)")
        #expect(try await ids().isEmpty)

        await engine.refresh()
        #expect(try await ids() == ["after"])
        #expect(try await marker() == "after")
    }

    @Test("X-d372aefb08: a complete poll that ends on a delete leaves the marker on the last message (#34)")
    func X_d372aefb08_completePollKeepsTheMarker() async throws {
        serve([
            ntfyEvent("m1", time: Self.at(0)),
            ntfyEvent("d1", event: "message_delete", sequenceID: "other", time: Self.at(1)),
        ], pageSize: 10)
        await makeEngine().refresh()
        #expect(try await marker() == "m1")
    }

    @Test("X-d372aefb08: a server that repeats the same cut answer isn't asked again")
    func X_d372aefb08_noProgressStops() async throws {
        stub.pollHandler = { _ in [ntfyEvent("d1", event: "message_delete", sequenceID: "s")] }
        stub.truncates = { _ in true }
        await makeEngine().refresh()
        #expect(stub.polls.map(\.since) == [.all, .id("d1")])
    }

    @Test("X-d372aefb08: resuming after an event leaves the marker's time, and never goes back or takes an unusable id")
    func X_d372aefb08_resumeSync() async throws {
        try await store.upsert([ntfyEvent("m1", time: Self.at(10))], subscriptionID: alerts.id, advancesSyncMarker: true)

        try await store.resumeSync(after: ntfyEvent("d0", event: "message_delete", time: Self.at(9)), subscriptionID: alerts.id)
        try await store.resumeSync(
            after: ntfyEvent(String(repeating: "x", count: 65), event: "message_delete", time: Self.at(20)),
            subscriptionID: alerts.id
        )
        #expect(try await marker() == "m1")

        try await store.resumeSync(after: ntfyEvent("d1", event: "message_delete", time: Self.at(20)), subscriptionID: alerts.id)
        #expect(try await marker() == "d1")
        let time = try await store.subscription(id: alerts.id)?.newestMessageTime
        #expect(time == Date(timeIntervalSince1970: TimeInterval(Self.at(10))))
    }
}
