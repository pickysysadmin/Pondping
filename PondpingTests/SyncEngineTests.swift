//
//  SyncEngineTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// `SyncEngine` against a scripted server and an in-memory store (#6).
@MainActor
@Suite("Sync engine")
struct SyncEngineTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let credentials = EphemeralCredentialStore()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot
    let backups: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        backups = try await store.addSubscription(topic: "backups", serverID: server.id)
    }

    private func makeEngine() -> SyncEngine {
        SyncEngine(subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory)
    }

    private func ids(_ subscription: SubscriptionSnapshot) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(subscription.id))).map(\.id.ntfyID))
    }

    // MARK: Catch-up

    @Test("A first refresh asks for everything, a later one resumes from the last id")
    func catchUpMarkers() async throws {
        stub.pollHandler = { poll in
            poll.topics == ["alerts"] && poll.since == .all ? [ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_001)] : []
        }
        let engine = makeEngine()

        await engine.refresh()
        #expect(try await ids(alerts) == ["a1", "a2"])
        #expect(stub.polls.map(\.since) == [.all, .all])

        await engine.refresh()
        #expect(stub.polls.suffix(2).map(\.since) == [.id("a2"), .all],
                "alerts resumes from its marker; backups has never had a message")
    }

    @Test("Missed messages are fetched after a relaunch, from the stored marker")
    func relaunchCatchUp() async throws {
        try await store.upsert([ntfyEvent("old")], subscriptionID: alerts.id, advancesSyncMarker: true)
        stub.pollHandler = { poll in
            poll.since == .id("old") ? [ntfyEvent("missed", time: 1_700_000_100)] : []
        }

        // A fresh engine stands in for the relaunched app: the marker comes
        // from the store, not from memory.
        await makeEngine().refresh()

        #expect(try await ids(alerts) == ["old", "missed"])
    }

    @Test("Deletes remove, clears mark read, and both act in arrival order")
    func deleteAndClear() async throws {
        stub.pollHandler = { poll in
            guard poll.topics == ["alerts"] else { return [] }
            return [
                ntfyEvent("a1", sequenceID: "s1"),
                ntfyEvent("a2", sequenceID: "s2", time: 1_700_000_001),
                ntfyEvent("d1", event: "message_delete", sequenceID: "s1", time: 1_700_000_002),
                ntfyEvent("c2", event: "message_clear", sequenceID: "s2", time: 1_700_000_003),
                // Republished after the delete: it must survive.
                ntfyEvent("a3", sequenceID: "s1", time: 1_700_000_004),
            ]
        }

        await makeEngine().refresh()

        let stored = try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id)))
        #expect(Set(stored.map(\.id.ntfyID)) == ["a2", "a3"])
        #expect(stored.first { $0.id.ntfyID == "a2" }?.isRead == true)
        #expect(stored.first { $0.id.ntfyID == "a3" }?.isRead == false)
    }

    // THREAT-MODEL I5
    @Test("A delete or clear touches only its own topic, even when another topic uses the same sequence IDs")
    func deleteAndClearStayInTheirTopic() async throws {
        // Sequence IDs are the publisher's, so two topics can share them.
        stub.pollHandler = { poll in
            switch (poll.topics, poll.since == .all) {
            case (["alerts"], true):
                [ntfyEvent("a1", sequenceID: "s1"), ntfyEvent("a2", sequenceID: "s2")]
            case (["alerts"], false):
                [
                    ntfyEvent("d1", event: "message_delete", sequenceID: "s1", time: 1_700_000_002),
                    ntfyEvent("c2", event: "message_clear", sequenceID: "s2", time: 1_700_000_003),
                ]
            case (["backups"], true):
                [ntfyEvent("b1", topic: "backups", sequenceID: "s1"), ntfyEvent("b2", topic: "backups", sequenceID: "s2")]
            default:
                []
            }
        }

        let engine = makeEngine()
        await engine.refresh()
        await engine.refresh()

        #expect(try await ids(alerts) == ["a2"])
        #expect(try await ids(backups) == ["b1", "b2"], "the delete didn't reach the other topic")
        let backupRows = try await store.messages(matching: MessageQuery(scope: .subscription(backups.id)))
        #expect(backupRows.allSatisfy { !$0.isRead }, "nor did the clear")
    }

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: a server that never finishes its poll doesn't hold up the others' catch-up",
          .timeLimit(.minutes(1)))
    func f_a865219ce5_slowServerDoesNotStallRefresh() async throws {
        // Added after `server`, so the slow one is polled first.
        let fast = try await store.addServer(try NtfyServerURL("https://fast.example.com"), authKind: .none, usesRelay: true)
        let news = try await store.addSubscription(topic: "news", serverID: fast.id)
        stub.pollGate = { poll in
            // A trickle: nothing ends it but cancellation.
            if poll.server == "https://ntfy.example.com" { try await Task.sleep(for: .seconds(3600)) }
        }
        stub.pollHandler = { poll in poll.topics == ["news"] ? [ntfyEvent("n1", topic: "news")] : [] }
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            serverDeadline: .milliseconds(300)
        )

        await engine.refresh()

        #expect(try await ids(news) == ["n1"])
        #expect(engine.state(for: server.id) == .failed(.unreachable))
        #expect(engine.state(for: fast.id) == .idle)
    }

    // MARK: Running out of background time (#89)

    /// `alerts` answers, and `backups`, polled after it, never does.
    private func stallBackups() {
        stub.pollHandler = { poll in poll.topics == ["alerts"] ? [ntfyEvent("a1")] : [] }
        stub.pollGate = { poll in
            if poll.topics == ["backups"] { try await Task.sleep(for: .seconds(3600)) }
        }
    }

    @Test("Cancelling a background refresh stops every server's, and keeps what had arrived (#89)",
          .timeLimit(.minutes(1)))
    func cancelledBackgroundRefreshStops() async throws {
        let third = try await store.addSubscription(topic: "third", serverID: server.id)
        stallBackups()
        var reloads = 0
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            didChangeStore: { reloads += 1 }
        )

        let caller = Task { await engine.refreshUntilCancelled() }
        #expect(await eventually { stub.polls.count == 2 })
        caller.cancel()
        await caller.value

        #expect(!engine.isRefreshing, "nothing is left running")
        #expect(stub.polls.map(\.topics) == [["alerts"], ["backups"]], "the next topic isn't polled")
        #expect(try await ids(alerts) == ["a1"], "what had arrived is kept")
        #expect(engine.state(for: server.id) == .idle, "running out of time isn't the server's failure")
        #expect(reloads == 0)

        stub.pollGate = { _ in }
        await engine.refresh()
        #expect(stub.polls.last?.topics == [third.topic])
    }

    @Test("A poll that answers after the cancel isn't stored (#89)", .timeLimit(.minutes(1)))
    func cancelledRefreshStoresNothingMore() async throws {
        stub.pollHandler = { _ in [ntfyEvent("late")] }
        // Answers instead of throwing when it's cancelled.
        stub.pollGate = { _ in try? await Task.sleep(for: .seconds(3600)) }
        let engine = makeEngine()

        let caller = Task { await engine.refreshUntilCancelled() }
        #expect(await eventually { stub.polls.count == 1 })
        caller.cancel()
        await caller.value

        #expect(try await ids(alerts).isEmpty)
        #expect(try await store.lastMessageID(for: alerts.id) == nil, "so the next refresh fetches it")
        #expect(stub.polls.count == 1)
    }

    @Test("A background refresh that runs out of time leaves a refresh the reader asked for (#89)",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func cancelledBackgroundRefreshLeavesTheReaders(readerIsFirst: Bool) async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        stub.pollGate = { poll in
            if poll.topics == ["alerts"] { for await _ in gate {} }
            try Task.checkCancellation()
        }
        stub.pollHandler = { poll in poll.topics == ["backups"] ? [ntfyEvent("b1", topic: "backups")] : [] }
        let engine = makeEngine()

        var readers: Task<Void, Never>?
        if readerIsFirst {
            readers = Task { await engine.refresh() }
            #expect(await eventually { stub.polls.count == 1 })
        }
        let background = Task { await engine.refreshUntilCancelled() }
        #expect(await eventually { stub.polls.count == 1 })
        if !readerIsFirst { readers = Task { await engine.refresh() } }
        // Let the second caller join.
        try await Task.sleep(for: .milliseconds(50))

        background.cancel()
        await background.value
        #expect(engine.isRefreshing, "the background caller returned without waiting for it")

        open.finish()
        await readers?.value
        #expect(try await ids(backups) == ["b1"])
        #expect(stub.polls.count == 2, "one refresh served both")
    }

    @Test("Cancelling the reader's refresh doesn't stop it, as when a pulled list goes away (#89)",
          .timeLimit(.minutes(1)))
    func cancelledReaderRefreshCarriesOn() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        stub.pollGate = { poll in
            if poll.topics == ["alerts"] { for await _ in gate {} }
            try Task.checkCancellation()
        }
        stub.pollHandler = { poll in poll.topics == ["backups"] ? [ntfyEvent("b1", topic: "backups")] : [] }
        let engine = makeEngine()

        let caller = Task { await engine.refresh() }
        #expect(await eventually { stub.polls.count == 1 })
        caller.cancel()
        open.finish()
        await caller.value

        #expect(try await ids(backups) == ["b1"])
    }

    // MARK: Unread over a replayed clear (#34)

    /// ntfy's cache hands a clear back on every `since=` poll until a newer
    /// message moves the marker past it. These play the reader's own read
    /// coming back from the server after they marked the message unread.
    private func serveMessageAndClear(clearTime: Int = 1_700_000_001) {
        stub.pollHandler = { poll in
            guard poll.topics == ["alerts"] else { return [] }
            let clear = ntfyEvent("c1", event: "message_clear", sequenceID: "s1", time: clearTime)
            return poll.since == .all ? [ntfyEvent("a1", sequenceID: "s1"), clear] : [clear]
        }
    }

    private func isRead(_ ntfyID: String) async throws -> Bool? {
        try await store.message(id: MessageID(subscriptionID: alerts.id, ntfyID: ntfyID))?.isRead
    }

    @Test("A message marked unread stays unread when a refresh replays the clear it already had")
    func unreadSurvivesReplayedClear() async throws {
        serveMessageAndClear()
        let engine = makeEngine()
        await engine.refresh()
        #expect(try await isRead("a1") == true, "the clear applies the first time")

        try await store.setRead([MessageID(subscriptionID: alerts.id, ntfyID: "a1")], false)
        await engine.refresh()

        #expect(stub.polls.last { $0.topics == ["alerts"] }?.since == .id("a1"), "the same clear comes back from the cache")
        #expect(try await isRead("a1") == false)
    }

    @Test("The unread also outlasts a relaunch, whose refresh comes from a fresh engine")
    func unreadSurvivesRelaunch() async throws {
        serveMessageAndClear()
        await makeEngine().refresh()
        try await store.setRead([MessageID(subscriptionID: alerts.id, ntfyID: "a1")], false)

        // Background refresh runs the same catch-up through a new engine.
        await makeEngine().refresh()
        await makeEngine().refresh()

        #expect(try await isRead("a1") == false)
    }

    @Test("An unread before the clear first arrives still wins, as when the reader's clear went out before the next poll")
    func unreadBeatsClearSeenLate() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: alerts.id, ntfyID: "a1")
        try await store.setRead([id], true)
        try await store.removeAllPendingClears()   // sent
        try await store.setRead([id], false)
        serveMessageAndClear()

        await makeEngine().refresh()

        #expect(try await isRead("a1") == false)
    }

    @Test("A clear sent after the unread, from any device, marks it read again")
    func laterClearWins() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: alerts.id, ntfyID: "a1")
        try await store.setRead([id], true)
        try await store.setRead([id], false)
        serveMessageAndClear(clearTime: Int(Date.now.timeIntervalSince1970) + 60)

        await makeEngine().refresh()

        #expect(try await isRead("a1") == true)
    }

    @Test("A message never marked unread here is still read by a clear, and its snapshot keeps readAt nil while unread")
    func clearReadsUntouchedMessage() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: alerts.id, ntfyID: "a1")
        try await store.setRead([id], true)
        try await store.setRead([id], false)
        #expect(try await store.message(id: id)?.readAt == nil, "an unread row's stored time isn't a read time")

        try await store.upsert([ntfyEvent("b1", sequenceID: "s2", time: 1_700_000_000)], subscriptionID: alerts.id, advancesSyncMarker: false)
        stub.pollHandler = { poll in
            poll.topics == ["alerts"] ? [ntfyEvent("c2", event: "message_clear", sequenceID: "s2", time: 1_700_000_001)] : []
        }

        await makeEngine().refresh()

        #expect(try await isRead("b1") == true)
        #expect(try await isRead("a1") == false)
    }

    @Test("A delete hands its attachment files on for removal (#10)")
    func deleteRemovesFiles() async throws {
        let attachment = NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png")
        try await store.upsert([Sample.message("a1", attachment: attachment)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setAttachmentLocalPath("Attachments/x/a1.png", id: MessageID(subscriptionID: alerts.id, ntfyID: "a1"))
        stub.pollHandler = { poll in
            poll.topics == ["alerts"] ? [ntfyEvent("d1", event: "message_delete", sequenceID: "a1", time: 1_800_000_001)] : []
        }
        var removed: [RemovalResult] = []
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            didRemove: { removed.append($0) }
        )

        await engine.refresh()

        #expect(removed == [RemovalResult(messageCount: 1, attachmentLocalPaths: ["Attachments/x/a1.png"])])
    }

    @Test("An update replaces its message in place, unread again")
    func updateReplaces() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1", message: "50%")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: alerts.id, ntfyID: "a1"), true)

        let result = try await store.upsert(
            [ntfyEvent("a2", sequenceID: "s1", time: 1_700_000_010, message: "100%")],
            subscriptionID: alerts.id,
            advancesSyncMarker: true
        )

        let stored = try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id)))
        #expect(stored.count == 1)
        #expect(stored.first?.id.ntfyID == "a2")
        #expect(stored.first?.body == "100%")
        #expect(stored.first?.isRead == false)
        #expect(result.inserted == [MessageID(subscriptionID: alerts.id, ntfyID: "a2")])
        #expect(try await store.lastMessageID(for: alerts.id) == "a2")
    }

    @Test("A 403 flags one topic and the others still sync")
    func forbiddenTopic() async throws {
        stub.pollHandler = { poll in
            if poll.topics == ["alerts"] { throw NtfyError.unauthorized(status: 403) }
            return [ntfyEvent("b1", topic: "backups")]
        }
        let engine = makeEngine()

        await engine.refresh()

        #expect(engine.topicProblems[alerts.id] == .forbidden)
        #expect(try await ids(backups) == ["b1"])
        #expect(engine.state(for: server.id) == .idle)
    }

    @Test(
        "A server-wide failure stops the catch-up and is reported",
        arguments: [
            (NtfyError.unauthorized(status: 401) as any Error, SyncProblem.unauthorized),
            (URLError(.cannotFindHost), .unreachable),
            (URLError(.serverCertificateUntrusted), .tls),
        ]
    )
    func serverFailure(error: any Error, expected: SyncProblem) async throws {
        stub.pollHandler = { _ in throw error }
        let engine = makeEngine()

        await engine.refresh()

        #expect(engine.state(for: server.id) == .failed(expected))
        #expect(stub.polls.count == 1, "the second topic would fail the same way")
    }

    @Test("Stored credentials are sent; a server without sign-in sends none")
    func credentialsUsed() async throws {
        let signedIn = try await store.addServer(try NtfyServerURL("https://private.example.com"), authKind: .token, usesRelay: true)
        _ = try await store.addSubscription(topic: "secret", serverID: signedIn.id)
        try credentials.save(.token("tk_abc"), for: try NtfyServerURL("https://private.example.com"))

        await makeEngine().refresh()

        #expect(stub.credentialsSeen.contains(.token("tk_abc")))
        #expect(stub.credentialsSeen.contains(nil))
    }

    // MARK: Live

    // THREAT-MODEL I5
    @Test("One stream per server, on a multi-topic URL; it catches up once connected")
    func liveStream() async throws {
        let engine = makeEngine()
        await engine.startLive()

        let stream = try #require(stub.streams.first)
        #expect(stub.streams.count == 1)
        #expect(stream.topics == ["alerts", "backups"])
        #expect(engine.state(for: server.id) == .connecting)
        #expect(stub.polls.isEmpty, "the catch-up waits for the stream to open")

        stub.send(.connected)
        #expect(await eventually { engine.state(for: server.id) == .live })
        #expect(await eventually { stub.polls.count == 2 })

        stub.send(.message(ntfyEvent("live1", topic: "backups")))
        #expect(try await eventually { try await ids(backups) == ["live1"] })
        #expect(try await ids(alerts).isEmpty, "routed by the message's topic")
    }

    @Test("A dropped stream shows as reconnecting, then live again")
    func reconnecting() async throws {
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { engine.state(for: server.id) == .live })

        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(1)))
        #expect(await eventually { engine.state(for: server.id) == .reconnecting(.unreachable) })

        stub.send(.connected)
        #expect(await eventually { engine.state(for: server.id) == .live })
        #expect(await eventually { stub.polls.count == 4 }, "each topic catches up again after a drop (#112)")
    }

    @Test("A 403 on the stream finds the refused topic and reopens without it")
    func forbiddenStream() async throws {
        stub.pollHandler = { poll in
            if poll.topics == ["alerts"] { throw NtfyError.unauthorized(status: 403) }
            return []
        }
        let engine = makeEngine()
        await engine.startLive()

        stub.send(.failed(.unauthorized(status: 403)))

        #expect(await eventually { stub.streams.count == 2 })
        #expect(stub.streams.last?.topics == ["backups"])
        #expect(engine.topicProblems[alerts.id] == .forbidden)
    }

    /// The terms are the account's, so every topic is refused, and a refresh
    /// after they're accepted brings them all back (#145). Nothing queued goes
    /// out meanwhile: the server would only refuse it.
    @Test("Terms not accepted flags each topic, holds its outbox, and a refresh recovers (#145)")
    func termsNotAccepted() async throws {
        let accepted = LockedCounter()
        stub.pollHandler = { _ in
            if accepted.count == 0 { throw NtfyError.termsNotAccepted }
            return []
        }
        let engine = makeEngine()
        await engine.startLive()
        stub.send(.failed(.termsNotAccepted))

        #expect(await eventually { engine.topicProblems.count == 2 })
        #expect(engine.topicProblems[alerts.id] == .termsNotAccepted)
        #expect(engine.topicProblems[backups.id] == .termsNotAccepted)
        #expect(await eventually { engine.state(for: server.id) == .idle }, "no topic is left to stream")
        #expect(engine.holdsOutbox(of: alerts.id), "a clear waits until the terms are accepted")
        #expect(stub.streams.count == 1)

        await engine.refresh()
        #expect(engine.topicProblems[alerts.id] == .termsNotAccepted)
        #expect(engine.holdsOutbox(of: alerts.id))

        _ = accepted.next()
        await engine.refresh()
        #expect(engine.topicProblems.isEmpty)
        #expect(await eventually { stub.streams.count == 2 })
        #expect(stub.streams.last?.topics == ["alerts", "backups"])
        stub.send(.connected)
        #expect(await eventually { !engine.holdsOutbox(of: alerts.id) })
    }

    @Test("A refused sign-in on the stream fails the server without retrying")
    func unauthorizedStream() async throws {
        let engine = makeEngine()
        await engine.startLive()

        stub.send(.failed(.unauthorized(status: 401)))

        #expect(await eventually { engine.state(for: server.id) == .failed(.unauthorized) })
        #expect(stub.streams.count == 1)
    }

    @Test("Stopping closes the streams and a subscribe while stopped opens none")
    func stopLive() async throws {
        let engine = makeEngine()
        await engine.startLive()
        engine.stopLive()

        #expect(engine.state(for: server.id) == .idle)
        #expect(!engine.isLive)

        let added = try await store.addSubscription(topic: "new", serverID: server.id)
        await engine.didSubscribe([added], serverID: server.id).value
        #expect(stub.streams.count == 1)
        #expect(stub.polls.map(\.topics) == [["new"]], "the new topic is still caught up")
    }

    @Test("Subscribing while live reopens the server's stream with the new topic")
    func subscribeWhileLive() async throws {
        let engine = makeEngine()
        await engine.startLive()

        let added = try await store.addSubscription(topic: "new", serverID: server.id)
        await engine.didSubscribe([added], serverID: server.id).value

        #expect(stub.streams.count == 2)
        #expect(stub.streams.last?.topics == ["alerts", "backups", "new"])
    }

    @Test("Subscribing doesn't wait for the catch-up, which has a deadline of its own (#91)", .timeLimit(.minutes(1)))
    func subscribeToSlowServer() async throws {
        let other = try await store.addServer(try NtfyServerURL("https://other.example.com"), authKind: .none, usesRelay: true)
        _ = try await store.addSubscription(topic: "news", serverID: other.id)
        let added = try await store.addSubscription(topic: "new", serverID: server.id)
        // A trickle: nothing ends it but cancellation.
        stub.pollGate = { poll in
            if poll.topics == ["new"] { try await Task.sleep(for: .seconds(3600)) }
        }
        var reloads = 0
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            didChangeStore: { reloads += 1 }, serverDeadline: .milliseconds(300)
        )

        let catchUp = engine.didSubscribe([added], serverID: server.id)
        #expect(await eventually { reloads == 1 }, "the topic shows before its catch-up ends")
        #expect(engine.state(for: server.id) == .idle)

        await catchUp.value
        #expect(engine.state(for: server.id) == .failed(.unreachable))
        #expect(reloads == 2)
    }

    @Test("A slow catch-up after a subscribe still reopens the stream with the new topic (#91)", .timeLimit(.minutes(1)))
    func slowSubscribeWhileLive() async throws {
        stub.pollGate = { _ in try await Task.sleep(for: .seconds(3600)) }
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            serverDeadline: .milliseconds(300)
        )
        await engine.startLive()
        let added = try await store.addSubscription(topic: "new", serverID: server.id)

        await engine.didSubscribe([added], serverID: server.id).value

        #expect(stub.streams.last?.topics == ["alerts", "backups", "new"])
        engine.stopLive()
    }

    @Test("A server with no topics gets no stream")
    func emptyServer() async throws {
        let empty = try await store.addServer(try NtfyServerURL("https://empty.example.com"), authKind: .none, usesRelay: true)
        let engine = makeEngine()
        await engine.startLive()

        #expect(stub.streams.map(\.server) == ["https://ntfy.example.com"])
        #expect(engine.state(for: empty.id) == .idle)
    }

    @Test("The store-change callback fires after live writes")
    func changeCallback() async throws {
        var calls = 0
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            didChangeStore: { calls += 1 }
        )
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { calls == 1 })
        stub.send(.message(ntfyEvent("x", topic: "alerts")))
        #expect(await eventually { calls == 2 })
    }

    @Test("A live clear that marks nothing doesn't reload the panes, and one that does still reloads (#136)")
    func clearThatChangedNothing() async throws {
        var calls = 0
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory,
            didChangeStore: { calls += 1 }
        )
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { calls == 1 })
        for (offset, id) in ["mine", "other", "kept"].enumerated() {
            stub.send(.message(ntfyEvent(id, topic: "alerts", time: 1_700_000_000 + offset)))
        }
        #expect(await eventually { calls == 4 })
        // Read here, and unread again here after it was read.
        let kept = MessageID(subscriptionID: alerts.id, ntfyID: "kept")
        try await store.setRead([MessageID(subscriptionID: alerts.id, ntfyID: "mine"), kept], true)
        try await store.setRead([kept], false)

        // This device's own read coming back, one older than the reader's
        // unread, and one for a message that isn't stored.
        for (id, sequence) in [("c1", "mine"), ("c2", "kept"), ("c3", "unknown")] {
            stub.send(.message(ntfyEvent(id, topic: "alerts", event: "message_clear", sequenceID: sequence, time: 1_700_000_010)))
        }
        // Applied in order, so once this one is, any reload those asked for
        // has been asked for already.
        stub.send(.message(ntfyEvent("c4", topic: "alerts", event: "message_clear", sequenceID: "other", time: 1_700_000_010)))

        #expect(try await eventually { try await isRead("other") == true })
        #expect(await eventually { calls >= 5 })
        #expect(calls == 5, "only the clear that marked a message read reloads")
        #expect(try await isRead("kept") == false)
        #expect(try await store.lastMessageID(for: alerts.id) == "kept", "a clear never moves the marker")
    }
}

@Suite("Sync problems")
struct SyncProblemTests {

    @Test(
        "Errors are sorted into the cases the sidebar tells apart",
        arguments: [
            (NtfyError.unauthorized(status: 401) as any Error, SyncProblem.unauthorized),
            (NtfyError.unauthorized(status: 403), .forbidden),
            (NtfyError.termsNotAccepted, .termsNotAccepted),
            (URLError(.cannotConnectToHost), .unreachable),
            (URLError(.timedOut), .unreachable),
            (URLError(.notConnectedToInternet), .unreachable),
            (URLError(.serverCertificateHasBadDate), .tls),
            (URLError(.secureConnectionFailed), .tls),
            (URLError(.appTransportSecurityRequiresSecureConnection), .insecureConnection),
        ]
    )
    func classification(error: any Error, expected: SyncProblem) {
        #expect(SyncProblem(error) == expected)
    }

    @Test("Anything else keeps its own description")
    func other() {
        let problem = SyncProblem(NtfyError.httpFailure(status: 502))
        guard case .other(let message) = problem else {
            Issue.record("expected .other, got \(problem)")
            return
        }
        #expect(message.contains("502"))
    }
}

/// Catch-up through the real `NtfyClient` and `StubURLProtocol`, for what
/// depends on the HTTP status a server answers with (#58).
@MainActor
@Suite("Sync engine over HTTP", .serialized)
struct SyncEngineHTTPTests {

    let store: SwiftDataStore
    let alerts: SubscriptionSnapshot
    let backups: SubscriptionSnapshot
    let server: ServerSnapshot

    init() async throws {
        StubURLProtocol.reset()
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        backups = try await store.addSubscription(topic: "backups", serverID: server.id)
        // An 11-character id, as the stand-in server in #53 handed out. ntfy
        // 2.38.3 refuses it as a `since=` marker.
        try await store.upsert([ntfyEvent("short000001")], subscriptionID: alerts.id, advancesSyncMarker: true)
    }

    private func makeEngine() -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            makeAPI: { server, credentials in
                NtfyClient(server: server, credentials: credentials, session: StubURLProtocol.makeSession())
            }
        )
    }

    private func ids(_ subscription: SubscriptionSnapshot) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(subscription.id))).map(\.id.ntfyID))
    }

    /// The server's answer to a malformed `since=`, as ntfy 2.38.3 sends it.
    nonisolated private static let invalidSince = StubExchange.status(400, #"{"code":40008,"http":400,"error":"invalid since parameter"}"#)

    nonisolated private static func lines(_ messages: [(id: String, topic: String, time: Int)]) -> StubExchange {
        let body = messages.map { message in
            #"{"id":"\#(message.id)","time":\#(message.time),"event":"message","topic":"\#(message.topic)","message":"body"}"#
        }.joined(separator: "\n")
        return .ok(body + "\n")
    }

    /// The topic and `since=` of each poll, in order.
    private var polls: [String] {
        StubURLProtocol.requests.map { "\($0.path) since=\($0.queryValue("since") ?? "-")" }
    }

    @Test("A refused since= marker falls back to since=all, and the next topic is still polled")
    func refusedMarkerFallsBack() async throws {
        StubURLProtocol.install { request in
            switch (request.path, request.queryValue("since")) {
            case ("/alerts/json", "short000001"): Self.invalidSince
            case ("/alerts/json", "all"): Self.lines([("short000001", "alerts", 1_700_000_000), ("missed00001", "alerts", 1_700_000_100)])
            case ("/backups/json", "all"): Self.lines([("backup00001", "backups", 1_700_000_050)])
            default: .status(500, "unexpected request")
            }
        }
        defer { StubURLProtocol.reset() }
        let engine = makeEngine()

        await engine.refresh()

        #expect(polls == ["/alerts/json since=short000001", "/alerts/json since=all", "/backups/json since=all"])
        #expect(try await ids(alerts) == ["short000001", "missed00001"], "the stored message isn't duplicated")
        #expect(try await ids(backups) == ["backup00001"])
        #expect(try await store.lastMessageID(for: alerts.id) == "missed00001", "a newer message moves the marker on")
        #expect(engine.topicProblems.isEmpty)
        #expect(engine.state(for: server.id) == .idle)
    }

    @Test("A topic refused even at since=all is flagged, and the other topics still sync")
    func refusedTopicIsFlagged() async throws {
        StubURLProtocol.install { request in
            request.path == "/alerts/json"
                ? Self.invalidSince
                : Self.lines([("backup00001", "backups", 1_700_000_050)])
        }
        defer { StubURLProtocol.reset() }
        let engine = makeEngine()

        await engine.refresh()

        #expect(polls == ["/alerts/json since=short000001", "/alerts/json since=all", "/backups/json since=all"])
        #expect(try await ids(backups) == ["backup00001"])
        let problem = try #require(engine.topicProblems[alerts.id])
        guard case .other(let message) = problem else {
            Issue.record("expected .other, got \(problem)")
            return
        }
        #expect(message.contains("400"))
        #expect(engine.state(for: server.id) == .idle, "one topic's 400 doesn't fail the server")
    }

    @Test("A 400 at since=all isn't retried")
    func noRetryFromAll() async throws {
        let fresh = try await store.addSubscription(topic: "fresh", serverID: server.id)
        StubURLProtocol.install { _ in Self.invalidSince }
        defer { StubURLProtocol.reset() }
        let engine = makeEngine()

        await engine.didSubscribe([fresh], serverID: server.id).value

        #expect(polls == ["/fresh/json since=all"])
        #expect(engine.topicProblems[fresh.id] != nil)
    }
}
