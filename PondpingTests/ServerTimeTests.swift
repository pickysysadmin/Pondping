//
//  ServerTimeTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// One server's time doesn't count against the others, and a removed server
/// gets no more requests (#103). Named after the fourth audit's finding ids.
/// Since #114 each server has a lane, so these check that the others aren't
/// kept waiting, where they used to check the order servers were visited in.
@MainActor
@Suite("Server time")
struct ServerTimeTests {

    nonisolated static let slowHost = "https://slow.example.com"
    nonisolated static let fastHost = "https://fast.example.com"

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let fetcher = FakeAttachmentFetcher()
    let serverTime = ServerTime()
    let lanes = ServerLanes()
    let files: AttachmentFiles
    /// Added first, so it was visited first while servers took turns.
    let slow: ServerSnapshot
    let fast: ServerSnapshot
    let flood: SubscriptionSnapshot
    let news: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        files = AttachmentFiles(root: FileManager.default.temporaryDirectory
            .appending(path: "PondpingServerTime-\(UUID().uuidString)", directoryHint: .isDirectory))
        slow = try await store.addServer(try NtfyServerURL(Self.slowHost), authKind: .none, usesRelay: true)
        fast = try await store.addServer(try NtfyServerURL(Self.fastHost), authKind: .none, usesRelay: true)
        flood = try await store.addSubscription(topic: "flood", serverID: slow.id)
        news = try await store.addSubscription(topic: "news", serverID: fast.id)
    }

    // MARK: Helpers

    private func makeEngine(
        deadline: Duration = .seconds(30), short: Duration = SyncEngine.shortDeadline
    ) -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            serverDeadline: deadline, serverTime: serverTime, shortDeadline: short, lanes: lanes
        )
    }

    private func makeSender(deadline: Duration = .seconds(30)) -> OutboxSender {
        OutboxSender.readSync(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            isEnabled: { true }, retryDelays: [.seconds(3600)],
            sendDeadline: deadline, lanes: lanes
        )
    }

    private func makeDownloader() -> AttachmentDownloader {
        AttachmentDownloader(
            messages: store, subscriptions: store, credentials: EphemeralCredentialStore(),
            files: files, fetcher: fetcher,
            preferences: { AttachmentPreferences() }, now: { TestDate.reference },
            lanes: lanes
        )
    }

    /// What `SubscriptionManager.removeServer` does.
    private func remove(_ server: ServerSnapshot, from engine: SyncEngine? = nil) async throws {
        try await store.deleteServer(id: server.id)
        lanes.close(server.id)
        await engine?.reconnect(serverID: server.id)
    }

    private func isStored(_ id: String, in topic: SubscriptionSnapshot) async throws -> Bool {
        try await store.message(id: MessageID(subscriptionID: topic.id, ntfyID: id)) != nil
    }

    /// Never answers `server`'s polls until they're cancelled.
    private func stallPolls(of host: String = ServerTimeTests.slowHost) {
        stub.pollGate = { poll in
            if poll.server == host { try await Task.sleep(for: .seconds(3600)) }
        }
    }

    /// Stores `count` messages with a file each on a server's file route.
    /// The slow server's are newer, so they're first in the queue.
    private func receiveFiles(_ count: Int, in topic: SubscriptionSnapshot) async throws {
        let isSlow = topic.id == flood.id
        let host = isSlow ? Self.slowHost : Self.fastHost
        try await store.upsert((0..<count).map { index in
            Sample.message(
                "\(topic.topic)\(index)", at: TestDate.reference.addingTimeInterval(Double((isSlow ? 1_000 : 0) + index)),
                attachment: NtfyAttachment(
                    name: "\(index).png", type: "image/png", size: 1_000,
                    expires: TestDate.reference.addingTimeInterval(3_600), url: "\(host)/file/\(topic.topic)\(index).png"
                )
            )
        }, subscriptionID: topic.id, advancesSyncMarker: true)
    }

    /// Queues clears: the slow server's first, by their far-future times.
    private func queueClears(slow slowCount: Int, fast fastCount: Int = 1) async throws {
        try await store.upsert(
            (0..<slowCount).map { ntfyEvent("s\($0)", topic: "flood", time: 32_503_680_000 + $0) },
            subscriptionID: flood.id, advancesSyncMarker: true
        )
        try await store.upsert(
            (0..<fastCount).map { ntfyEvent("f\($0)", topic: "news", time: 1_700_000_000 + $0) },
            subscriptionID: news.id, advancesSyncMarker: true
        )
        try await store.markAllRead(in: .all, through: .distantFuture)
    }

    private var requestedHosts: [String] { fetcher.requests.compactMap { $0.url.host() } }

    // MARK: Catch-up

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: a stalled server leaves time for background refresh's later steps, and others' messages still arrive",
          .timeLimit(.minutes(1)))
    func f_a865219ce5_backgroundRefreshReachesLaterSteps() async throws {
        stallPolls()
        stub.pollHandler = { $0.topics == ["news"] ? [ntfyEvent("n1", topic: "news")] : [] }
        let engine = makeEngine(short: .milliseconds(300))
        var ranLater = false

        await BackgroundRefresh(serverTime: serverTime, isTimeLimited: true, steps: [
            .stopping { await engine.refreshUntilCancelled() },
            .stopping { ranLater = true },
        ]).run()

        #expect(ranLater)
        #expect(try await isStored("n1", in: news))
        #expect(engine.state(for: slow.id) == .idle, "the short deadline isn't the server's failure")
        #expect(!serverTime.isShort, "back to the full deadlines")
    }

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: the servers share the short deadline in the background, too", .timeLimit(.minutes(1)))
    func f_a865219ce5_backgroundTotal() async throws {
        stub.pollGate = { _ in try await Task.sleep(for: .seconds(3600)) }
        let engine = makeEngine(short: .milliseconds(500))
        serverTime.isShort = true

        let started = ContinuousClock.now
        await engine.refreshUntilCancelled()

        #expect(Set(stub.polls.map(\.server)) == [Self.slowHost, Self.fastHost], "neither waited for the other")
        #expect(ContinuousClock.now - started < .milliseconds(950), "one deadline for both, not one each")
        #expect(SyncEngine.shortDeadline == .seconds(8))
    }

    @Test("A reader who joins a background refresh gets the full deadline for a server it cut short (#103)",
          .timeLimit(.minutes(1)))
    func readerJoinsShortRefresh() async throws {
        let tries = LockedCounter()
        stub.pollGate = { poll in
            // Too slow for the short deadline, once. The fast server holds
            // the refresh open while the reader joins.
            if poll.server == Self.slowHost, tries.next() == 0 { try await Task.sleep(for: .seconds(3600)) }
            if poll.server == Self.fastHost { try await Task.sleep(for: .milliseconds(150)) }
        }
        stub.pollHandler = { $0.topics == ["flood"] ? [ntfyEvent("s1", topic: "flood")] : [] }
        let engine = makeEngine(short: .milliseconds(300))
        serverTime.isShort = true

        let background = Task { await engine.refreshUntilCancelled() }
        #expect(await eventually { stub.polls.count == 2 })
        await engine.refresh()
        await background.value

        #expect(try await store.message(id: MessageID(subscriptionID: flood.id, ntfyID: "s1")) != nil)
    }

    // THREAT-MODEL I6b
    @Test("X-a69564f27d: a server that gives up or answers just before its deadline holds nobody up, however often",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func x_a69564f27d_slowWithinDeadline(fails: Bool) async throws {
        let isOver = LockedCounter()
        stub.pollGate = { poll in
            guard poll.server == Self.slowHost else { return }
            defer { _ = isOver.next() }
            try await Task.sleep(for: .milliseconds(700))
            if fails { throw URLError(.timedOut) }
        }
        let engine = makeEngine(deadline: .seconds(1))
        for round in 0..<2 {
            stub.pollHandler = { $0.topics == ["news"] ? [ntfyEvent("n\(round)", topic: "news", time: 1_700_000_000 + round)] : [] }
            let refresh = Task { await engine.refresh() }
            #expect(try await eventually { try await isStored("n\(round)", in: news) })
            #expect(isOver.count == round, "stored while the slow server was still busy")
            await refresh.value
        }
    }

    // THREAT-MODEL I6b
    @Test("X-a69564f27d: when iOS ends a refresh, a stalled server hasn't cost the others theirs, and isn't shown as failed",
          .timeLimit(.minutes(1)))
    func x_a69564f27d_innocentServerNotBlamed() async throws {
        stallPolls()
        stub.pollHandler = { $0.topics == ["news"] ? [ntfyEvent("n1", topic: "news")] : [] }
        let engine = makeEngine()

        let caller = Task { await engine.refreshUntilCancelled() }
        #expect(try await eventually { try await isStored("n1", in: news) })
        caller.cancel()
        await caller.value

        #expect(engine.state(for: slow.id) == .idle)
        #expect(engine.state(for: fast.id) == .idle)
    }

    // THREAT-MODEL I6f
    @Test("F-e10a5ff42f: a server removed during a refresh gets no poll and no stream", .timeLimit(.minutes(1)))
    func f_e10a5ff42f_removedDuringRefresh() async throws {
        _ = try await store.addSubscription(topic: "second", serverID: slow.id)
        let engine = makeEngine()
        await engine.startLive()
        let streamsBefore = stub.streams.count
        // Only the removal ends these.
        stub.pollGate = { _ in try await Task.sleep(for: .seconds(3600)) }

        let refresh = Task { await engine.refresh() }
        #expect(await eventually { stub.polls.count == 2 })
        let removed = ContinuousClock.now
        for server in [slow, fast] { try await remove(server, from: engine) }
        await refresh.value

        #expect(ContinuousClock.now - removed < .seconds(10), "ended by the removal, not by the 30 s deadline")

        #expect(Set(stub.polls.map(\.topics)) == [["flood"], ["news"]], "the slow server's second topic isn't asked for")
        #expect(stub.streams.count == streamsBefore, "no stream was reopened")
        #expect(engine.serverStates.isEmpty)
        engine.stopLive()
    }

    // THREAT-MODEL I6f
    @Test("F-e10a5ff42f: a topic unsubscribed during a refresh isn't polled, and the server's others still are",
          .timeLimit(.minutes(1)))
    func f_e10a5ff42f_unsubscribedDuringRefresh() async throws {
        _ = try await store.addSubscription(topic: "second", serverID: slow.id)
        _ = try await store.addSubscription(topic: "third", serverID: slow.id)
        let second = try #require(try await store.subscriptions().first { $0.topic == "second" })
        let engine = makeEngine()
        stub.pollHandler = { [ntfyEvent("m-\($0.topics[0])", topic: $0.topics[0])] }
        let (store, lanes, flood) = (store, lanes, flood)
        stub.pollGate = { poll in
            // The topic being polled and the one after it.
            guard poll.topics == ["flood"] else { return }
            for topic in [flood, second] {
                try await store.deleteSubscription(id: topic.id)
                await lanes.close(topic: topic.id, on: topic.serverID)
            }
        }

        await engine.refresh()

        #expect(stub.polls.filter { $0.server == Self.slowHost }.map(\.topics) == [["flood"], ["third"]])
        #expect(try await isStored("m-news", in: news))
        #expect(engine.state(for: slow.id) == .idle, "a removed topic isn't the server's failure")
    }

    // MARK: Outboxes

    // THREAT-MODEL I6b
    @Test("F-975d6dd6ed: a server that answers each clear just in time doesn't hold up the others', even ones queued later",
          .timeLimit(.minutes(1)))
    func f_975d6dd6ed_budgetPerServer() async throws {
        try await queueClears(slow: 60)
        stub.sendGate = { clear in
            if clear.server == Self.slowHost { try await Task.sleep(for: .milliseconds(100)) }
        }
        let sender = makeSender()
        let fastClears = { stub.clears.filter { $0.server == Self.fastHost }.count }

        let first = Task { await sender.send() }
        #expect(await eventually { fastClears() == 1 })
        try await store.upsert([ntfyEvent("f9", topic: "news", time: 1_700_000_900)], subscriptionID: news.id, advancesSyncMarker: true)
        try await store.setRead([MessageID(subscriptionID: news.id, ntfyID: "f9")], true)
        let second = Task { await sender.send() }
        #expect(await eventually { fastClears() == 2 })

        #expect(stub.clears.count < 40, "the slow server was still busy")
        try await remove(slow)
        await first.value
        await second.value
        #expect(!sender.isRetryScheduled, "nothing is left to send to a removed server")
    }

    // THREAT-MODEL I6f
    @Test("F-2dfdbcf7a9: a server removed during a drain gets no more clears, and the others' still go",
          .timeLimit(.minutes(1)))
    func f_2dfdbcf7a9_removedDuringDrain() async throws {
        try await queueClears(slow: 60)
        let (store, lanes, slow) = (store, lanes, slow)
        stub.sendGate = { clear in
            guard clear.server == Self.slowHost else { return }
            try await store.deleteServer(id: slow.id)
            await lanes.close(slow.id)
        }

        await makeSender().send()

        #expect(stub.clears.map(\.server).sorted() == [Self.fastHost, Self.slowHost])
    }

    // THREAT-MODEL I6b
    @Test("X-53a82563c9: a stalled clear leaves time for background refresh's later steps", .timeLimit(.minutes(1)))
    func x_53a82563c9_stalledClearInBackground() async throws {
        try await queueClears(slow: 2)
        stub.sendGate = { clear in
            if clear.server == Self.slowHost { try await Task.sleep(for: .seconds(3600)) }
        }
        let sender = makeSender()
        var ranLater = false

        // Takes `outboxLimit`, 3 s: the real limit is what's being tested.
        await BackgroundRefresh(serverTime: serverTime, isTimeLimited: true, steps: [
            .leaving(atMost: BackgroundRefresh.outboxLimit) { await sender.send() },
            .stopping { ranLater = true },
        ]).run()

        #expect(ranLater, "without waiting for the clear's own 30 s deadline")
        #expect(stub.clears.map(\.server).sorted() == [Self.fastHost, Self.slowHost])
        try await remove(slow)
    }

    // MARK: Attachments

    // THREAT-MODEL I6b
    @Test("F-ba47405925: a server whose files stall until the idle timeout holds up nobody else's",
          .timeLimit(.minutes(1)))
    func f_ba47405925_idleTimeout() async throws {
        try await receiveFiles(3, in: flood)
        try await receiveFiles(1, in: news)
        fetcher.respond { url in
            guard url.host() == "slow.example.com" else { return Data("file".utf8) }
            Thread.sleep(forTimeInterval: 0.5)
            // What the fetcher makes of the session's own timeout.
            throw AttachmentFetchError.transport("The request timed out.")
        }

        await makeDownloader().downloadPending()

        #expect(try #require(requestedHosts.firstIndex(of: "fast.example.com")) <= 1)
    }

    // THREAT-MODEL I6b
    @Test("F-ba47405925: a server whose files each arrive just in time holds up nobody else's, and still gets its own",
          .timeLimit(.minutes(1)))
    func f_ba47405925_budgetPerServer() async throws {
        try await receiveFiles(5, in: flood)
        try await receiveFiles(1, in: news)
        fetcher.respond { url in
            if url.host() == "slow.example.com" { Thread.sleep(forTimeInterval: 0.15) }
            return Data("file".utf8)
        }

        await makeDownloader().downloadPending()

        #expect(try #require(requestedHosts.firstIndex(of: "fast.example.com")) <= 1)
        #expect(try await store.allAwaitingAttachment(now: TestDate.reference).isEmpty, "nothing is dropped")
    }

    // THREAT-MODEL I6b
    @Test("X-067dbb9fdc / X-436c19c574: a download iOS cuts off has cost no other server its files, and stays queued",
          .timeLimit(.minutes(1)))
    func x_067dbb9fdc_cancelledSweep() async throws {
        try await receiveFiles(1, in: flood)
        try await receiveFiles(1, in: news)
        fetcher.stall { $0.host() == "slow.example.com" }
        let downloader = makeDownloader()
        let sweep = Task { await downloader.downloadPending() }
        #expect(try await eventually { try await store.allAwaitingAttachment(now: TestDate.reference).count == 1 })
        sweep.cancel()
        await sweep.value
        #expect(downloader.activity.isEmpty, "not shown as failed")

        // The same launch: being cut off isn't a failure.
        fetcher.stall { _ in false }
        await downloader.downloadPending()
        #expect(try await store.allAwaitingAttachment(now: TestDate.reference).isEmpty)
    }

    // THREAT-MODEL I6b
    @Test("X-436c19c574: new files from other servers download while one server's file is stalled",
          .timeLimit(.minutes(1)))
    func x_436c19c574_shortDeadline() async throws {
        try await receiveFiles(1, in: flood)
        fetcher.stall { $0.host() == "slow.example.com" }
        let downloader = makeDownloader()
        downloader.requestSweep()
        #expect(await eventually { requestedHosts == ["slow.example.com"] })

        try await receiveFiles(2, in: news)
        downloader.requestSweep()
        #expect(try await eventually { try await store.allAwaitingAttachment(now: TestDate.reference).count == 1 })

        #expect(requestedHosts == ["slow.example.com", "fast.example.com", "fast.example.com"])
        try await remove(slow)
        await downloader.downloadPending()
        #expect(downloader.activity.isEmpty)
    }

    // THREAT-MODEL I6f
    @Test("X-181d17e236 / X-9fea9b10a8: a sweep asks for nothing more once the server, topic or message is gone",
          .timeLimit(.minutes(1)), arguments: ["server", "topic", "messages"])
    func x_181d17e236_removedDuringSweep(removed: String) async throws {
        try await receiveFiles(4, in: flood)
        try await receiveFiles(1, in: news)
        let (store, lanes, slow, flood) = (store, lanes, slow, flood)
        fetcher.whileDownloading {
            switch removed {
            case "server":
                _ = try? await store.deleteServer(id: slow.id)
                await lanes.close(slow.id)
            case "topic":
                _ = try? await store.deleteSubscription(id: flood.id)
                await lanes.close(topic: flood.id, on: slow.id)
            default:
                let ids = (0..<4).map { MessageID(subscriptionID: flood.id, ntfyID: "flood\($0)") }
                _ = try? await store.deleteMessages(ids, sendsToServer: false)
            }
        }

        await makeDownloader().downloadPending()

        #expect(requestedHosts.sorted() == ["fast.example.com", "slow.example.com"])
    }

    // MARK: Orphans

    // THREAT-MODEL G3
    @Test("X-8c0c495679: a prune deletes what the extension stored for a topic as it was removed")
    func x_8c0c495679_orphans() async throws {
        try await receiveFiles(1, in: news)
        let gone = UUID()
        try await store.insertOrphan(subscriptionID: gone, path: "Attachments/orphan.png")
        #expect(try await store.messages(matching: MessageQuery(scope: .all)).count == 2)

        let removed = try await store.prune(RetentionRules(), now: TestDate.reference)

        #expect(removed.attachmentLocalPaths == ["Attachments/orphan.png"])
        #expect(try await store.messages(matching: MessageQuery(scope: .all)).map(\.id.subscriptionID) == [news.id])
        #expect(try await store.pendingClears(limit: 10).isEmpty)
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).isEmpty)
    }
}

private extension SwiftDataStore {
    /// What's left when a topic goes between the extension's check for it and
    /// its save.
    func insertOrphan(subscriptionID: UUID, path: String) throws {
        let row = try #require(Message(Sample.message("orphan"), subscriptionID: subscriptionID, latestTime: .distantFuture))
        row.attachmentLocalPath = path
        modelContext.insert(row)
        modelContext.insert(PendingClear(subscriptionID: subscriptionID, sequenceID: "orphan", messageTime: row.time))
        modelContext.insert(DeletedMessage(
            subscriptionID: subscriptionID, sequenceID: "other", ntfyID: "other",
            messageTime: row.time, deletedAt: row.time, awaitsServerDelete: true
        ))
        try modelContext.save()
    }
}
