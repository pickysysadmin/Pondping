//
//  MissedMessagesTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// ntfy leaves the oldest messages out of an answer over 10 MB, and the
/// reader is told (#109), after a dropped stream too (#112).
@MainActor
@Suite("Missed messages", .serialized)
struct MissedMessagesTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let settings = InMemorySettingsStore()
    let missed: MissedMessages
    let alerts: SubscriptionSnapshot

    init() async throws {
        StubURLProtocol.reset()
        store = try makeTestStore()
        missed = MissedMessages(storage: settings)
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func makeEngine(_ makeAPI: NtfyAPIFactory? = nil) -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            makeAPI: makeAPI ?? stub.factory, missedMessages: missed
        )
    }

    /// Seconds from when the test subscribed, by the server's clock.
    private func fromNow(_ seconds: Int) -> Int { Int(alerts.createdAt.timeIntervalSince1970) + seconds }

    // THREAT-MODEL I6e
    @Test("#109: the server's header reaches the topic's notice, and the marker still moves", arguments: [true, false])
    func headerIsRead(_ isDropped: Bool) async throws {
        try await store.upsert([ntfyEvent("old", time: fromNow(0))], subscriptionID: alerts.id, advancesSyncMarker: true)
        let line = #"{"id":"new","time":\#(fromNow(500)),"event":"message","topic":"alerts","message":"x"}"# + "\n"
        StubURLProtocol.install { _ in
            StubExchange(headers: isDropped ? ["X-Messages-Truncated": "1"] : [:], chunks: [Data(line.utf8)])
        }
        defer { StubURLProtocol.reset() }
        let session = StubURLProtocol.makeSession()

        await makeEngine { NtfyClient(server: $0, credentials: $1, session: session) }.refresh()

        #expect(missed.topics == (isDropped ? [alerts.id] : []))
        #expect(try await store.lastMessageID(for: alerts.id) == "new")
        // Nothing more to fetch, so it isn't carried on like a cut poll.
        #expect(StubURLProtocol.requests.count == 1)
    }

    // THREAT-MODEL I6e
    @Test("#112: a reconnect after a drop polls from the marker, so what the stream's replay left out is noticed")
    func reconnectAfterDropPolls() async throws {
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { stub.polls.count == 1 })
        stub.send(.message(ntfyEvent("before", time: fromNow(10))))
        #expect(try await eventually { try await store.lastMessageID(for: alerts.id) == "before" })

        let time = fromNow(500)
        stub.pollHandler = { _ in [ntfyEvent("kept", time: time)] }
        stub.dropsOldest = { _ in true }
        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(1)))
        stub.send(.connected)
        #expect(await eventually { missed.topics == [alerts.id] })
        #expect(stub.polls.map(\.since) == [.all, .id("before")])
        engine.stopLive()
    }

    // THREAT-MODEL I6e
    @Test("#112: if the poll after a drop fails, the stream's replay doesn't move the marker past the gap")
    func failedPollAfterDropHoldsTheMarker() async throws {
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        stub.send(.message(ntfyEvent("before", time: fromNow(10))))
        #expect(try await eventually { try await store.lastMessageID(for: alerts.id) == "before" })

        stub.pollHandler = { _ in throw URLError(.timedOut) }
        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(1)))
        stub.send(.connected)
        stub.send(.message(ntfyEvent("replayed", time: fromNow(500))))
        #expect(try await eventually {
            try await store.message(id: MessageID(subscriptionID: alerts.id, ntfyID: "replayed")) != nil
        })
        #expect(try await store.lastMessageID(for: alerts.id) == "before")
        engine.stopLive()
    }

    @Test("#112: a reconnect with no drop, after the stream's buffer overflowed, doesn't poll")
    func overflowDoesNotPoll() async throws {
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { stub.polls.count == 1 })
        stub.send(.connected)
        stub.send(.message(ntfyEvent("live", time: fromNow(10))))
        #expect(try await eventually { try await store.lastMessageID(for: alerts.id) == "live" })
        #expect(stub.polls.count == 1)
        engine.stopLive()
    }

    @Test("#109: a first catch-up counts only what was published after subscribing", arguments: [
        (-3_600, false), (60, true),
    ])
    func firstCatchUp(oldestKept: Int, isMissed: Bool) async throws {
        let time = fromNow(oldestKept)
        stub.pollHandler = { _ in [ntfyEvent("kept", time: time), ntfyEvent("newest", time: time + 7_200)] }
        stub.dropsOldest = { _ in true }
        await makeEngine().refresh()
        #expect(stub.polls.map(\.since) == [.all])
        #expect(missed.topics.contains(alerts.id) == isMissed)
    }

    @Test("#109: an answer with nothing readable still gives the notice")
    func nothingReadable() async throws {
        stub.dropsOldest = { _ in true }
        await makeEngine().refresh()
        #expect(missed.topics == [alerts.id])
    }

    @Test("#109: the notice outlasts complete polls and a relaunch, until it's dismissed")
    func staysUntilDismissed() async throws {
        missed.note(alerts.id)
        await makeEngine().refresh()
        #expect(missed.topics == [alerts.id])
        #expect(MissedMessages(storage: settings).topics == [alerts.id])

        missed.dismiss(alerts.id)
        #expect(missed.topics.isEmpty)
        #expect(MissedMessages(storage: settings).topics.isEmpty)
    }

    @Test("#109: an unsubscribed topic's notice is forgotten")
    func forgetsUnsubscribed() async throws {
        missed.note(alerts.id)
        try await store.deleteSubscription(id: alerts.id)
        await makeEngine().refresh()
        #expect(missed.topics.isEmpty)
    }

    @Test("#109: the topic's row in the sidebar says so")
    func sidebarLabel() {
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Backups", count: 18, isMuted: false, missedMessages: true)
            == "Backups, older messages missed, 18 unread")
    }
}
