//
//  ServerLanesTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Each server works in a lane of its own, and what they share is limited
/// without letting a server that stalls use it up (#114).
@MainActor
@Suite("Server lanes", .timeLimit(.minutes(1)))
struct ServerLanesTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let lanes = ServerLanes()

    init() throws { store = try makeTestStore() }

    /// Servers with one topic each, called "t0", "t1" and so on.
    private func addServers(_ count: Int) async throws -> [SubscriptionSnapshot] {
        var topics: [SubscriptionSnapshot] = []
        for index in 0..<count {
            let server = try await store.addServer(
                try NtfyServerURL("https://s\(index).example.com"), authKind: .none, usesRelay: false
            )
            topics.append(try await store.addSubscription(topic: "t\(index)", serverID: server.id))
        }
        return topics
    }

    private func makeEngine(deadline: Duration = .seconds(30)) -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            serverDeadline: deadline, lanes: lanes
        )
    }

    // MARK: Closing

    // THREAT-MODEL I6f
    @Test("Closing a lane or a topic cancels its own work only, and refuses more")
    func closing() async throws {
        let (server, other, topic) = (UUID(), UUID(), UUID())
        func start(_ server: UUID, _ topic: UUID? = nil) -> Task<Bool, Never> {
            Task {
                do { try await lanes.run(server, topic: topic) { try await Task.sleep(for: .seconds(3600)) } } catch { return error is CancellationError }
                return false
            }
        }
        let (whole, one, bystander) = (start(server), start(server, topic), start(other))
        try await Task.sleep(for: .milliseconds(50))

        lanes.close(topic: topic, on: server)
        #expect(await one.value)
        #expect(lanes.isClosed(server, topic: topic))
        #expect(!lanes.isClosed(server))
        #expect(try await lanes.run(server) { true }, "the server's other work carries on")

        lanes.close(server)
        #expect(await whole.value)
        await #expect(throws: CancellationError.self) { try await lanes.run(server) { Issue.record("ran in a closed lane") } }
        #expect(try await lanes.run(other) { true })
        bystander.cancel()
        #expect(await bystander.value, "a caller's cancel reaches the work")
    }

    // THREAT-MODEL I6f
    @Test("The app's own removal closes the lane: no request follows the one under way", arguments: [true, false])
    func managerCloses(removesServer: Bool) async throws {
        let topic = try await addServers(1)[0]
        _ = try await store.addSubscription(topic: "second", serverID: topic.serverID)
        let engine = makeEngine()
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            sync: engine, lanes: lanes
        )
        stub.pollGate = { poll in
            if poll.topics == ["t0"] { try await Task.sleep(for: .seconds(3600)) }
        }
        let refresh = Task { await engine.refresh() }
        #expect(await eventually { stub.polls.count == 1 })

        if removesServer {
            try await manager.removeServer(id: topic.serverID)
        } else {
            try await manager.unsubscribe(id: topic.id)
        }
        await refresh.value

        #expect(stub.polls.map(\.topics) == (removesServer ? [["t0"]] : [["t0"], ["second"]]))
    }

    // THREAT-MODEL I6f
    @Test("An import stops checking topics on a server that's removed meanwhile")
    func importStops() async throws {
        let topic = try await addServers(1)[0]
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            sync: makeEngine(), lanes: lanes
        )
        let (store, lanes) = (store, lanes)
        stub.pollGate = { _ in
            _ = try await store.deleteServer(id: topic.serverID)
            await lanes.close(topic.serverID)
        }
        let entries = ["a", "b", "c"].map { NtfyAccount.Entry(baseURL: "https://s0.example.com", topic: $0) }

        let failures = try await manager.importTopics(entries, serverID: topic.serverID)

        #expect(failures.isEmpty)
        #expect(stub.polls.map(\.topics) == [["a"]])
    }

    // THREAT-MODEL I6f
    @Test("A push check doesn't publish to a server removed while the relay answered")
    func pushCheckStops() async throws {
        let server = PushSample.server("https://s0.example.com", id: UUID())
        let lanes = lanes
        let published = LockedCounter()
        let check = PushHealthCheck(
            steps: .init(
                isAuthorized: { true }, hasToken: { true },
                register: { _ in lanes.close(server.id); return true },
                unregister: { _ in }, relayProblem: { nil },
                publish: { _, _ in _ = published.next() }
            ),
            storage: InMemorySettingsStore(), extensionPreferences: nil, lanes: lanes, timeout: .milliseconds(50)
        )

        #expect(await check.run(server: server).outcome == .publishFailed)
        #expect(published.count == 0)
    }

    // MARK: Side by side

    // THREAT-MODEL I6b
    @Test("Several stalled servers delay nobody's catch-up, and a refresh shows the others' before they're done")
    func manyStalled() async throws {
        let topics = try await addServers(12)
        let last = topics[11]
        stub.pollGate = { poll in
            if poll.topics != ["t11"] { try await Task.sleep(for: .seconds(3600)) }
        }
        stub.pollHandler = { [ntfyEvent("m", topic: $0.topics[0])] }
        var reloads = 0
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            didChangeStore: { reloads += 1 }, lanes: lanes
        )

        let refresh = Task { await engine.refresh() }
        #expect(await eventually { reloads == 1 })

        #expect(try await store.message(id: MessageID(subscriptionID: last.id, ntfyID: "m")) != nil)
        #expect(engine.isRefreshing)
        for topic in topics { lanes.close(topic.serverID) }
        await refresh.value
    }

    // MARK: App-wide limits

    // THREAT-MODEL I6b
    @Test("Polls waiting for a server don't use up the decoding limit, and those decoding keep to it")
    func workLimit() async throws {
        let limit = WorkLimit(1)
        let line = Data(#"{"id":"m","time":1700000000,"event":"message","topic":"alerts"}"#.utf8 + [0x0A])
        // More than the limit, each part way through an answer that stopped.
        let stalled = (0..<3).map { _ in
            let calls = LockedCounter()
            return Task {
                _ = try? await NtfyClient.decodePoll(next: {
                    if calls.next() == 0 { return line }
                    try await Task.sleep(for: .seconds(3600))
                    return nil
                }, limit: limit) { _ in }
            }
        }
        try await Task.sleep(for: .milliseconds(100))

        let running = Peak()
        try await withThrowingTaskGroup { group in
            for _ in 0..<5 {
                let calls = LockedCounter()
                group.addTask {
                    _ = try await NtfyClient.decodePoll(next: { calls.next() == 0 ? line : nil }, limit: limit) { _ in
                        await running.enter()
                        try await Task.sleep(for: .milliseconds(10))
                        await running.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await running.highest == 1)
        #expect(await running.entered == 5)
        for task in stalled { task.cancel() }
    }

    @Test("A cancelled wait for the limit ends, and doesn't lose a place")
    func workLimitCancel() async throws {
        let limit = WorkLimit(1)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let holder = Task { try await limit.run { for await _ in gate {} } }
        try await Task.sleep(for: .milliseconds(50))
        let waiter = Task { try await limit.run { Issue.record("ran after a cancel") } }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        open.finish()
        try await holder.value
        #expect(try await limit.run { true })
    }

    private func makeDownloader(
        _ fetcher: FakeAttachmentFetcher, room: Int64, deadline: Duration = .seconds(30)
    ) -> AttachmentDownloader {
        AttachmentDownloader(
            messages: store, subscriptions: store, credentials: EphemeralCredentialStore(),
            files: AttachmentFiles(root: FileManager.default.temporaryDirectory
                .appending(path: "PondpingLanes-\(UUID().uuidString)", directoryHint: .isDirectory)),
            fetcher: fetcher, preferences: { AttachmentPreferences() }, now: { TestDate.reference },
            measureStorage: { AttachmentStorage(usedBytes: AttachmentStorage.totalLimit - room, availableBytes: nil) },
            automaticDeadline: { _ in deadline }, lanes: lanes
        )
    }

    private func receiveFile(in topic: SubscriptionSnapshot, _ index: Int) async throws {
        try await store.upsert([Sample.message("f\(index)", at: TestDate.reference, attachment: NtfyAttachment(
            name: "f.png", type: "image/png", size: 1_000,
            expires: TestDate.reference.addingTimeInterval(3_600), url: "https://s\(index).example.com/file/f.png"
        ))], subscriptionID: topic.id, advancesSyncMarker: true)
    }

    // THREAT-MODEL I16a
    @Test("Downloads side by side don't each count on the same free space, and one that had to wait still comes")
    func reservedRoom() async throws {
        let topics = try await addServers(2)
        for (index, topic) in topics.enumerated() { try await receiveFile(in: topic, index) }
        let fetcher = FakeAttachmentFetcher()
        // Room for one file at the 15 MB limit, not two.
        let downloader = makeDownloader(fetcher, room: 20_000_000, deadline: .milliseconds(300))
        fetcher.stall { _ in true }
        downloader.requestSweep()
        #expect(await eventually { fetcher.requests.count == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(fetcher.requests.count == 1, "the second waits for the room the first may use")
        #expect(fetcher.requests[0].maxBytes == 15_000_000)

        // The first runs out of time and gives its room back.
        fetcher.stall { _ in false }
        #expect(await eventually { fetcher.requests.count == 2 })
        #expect(fetcher.requests[1].maxBytes == 15_000_000, "its own cap isn't lowered for the other's sake")
        #expect(try await eventually { try await store.allAwaitingAttachment(now: TestDate.reference).count == 1 })
    }

    @Test("Waiting for the downloads includes one that had to wait for room, so iOS doesn't suspend it (#33)")
    func waitsForRoomToo() async throws {
        let topics = try await addServers(2)
        for (index, topic) in topics.enumerated() { try await receiveFile(in: topic, index) }
        let fetcher = FakeAttachmentFetcher()
        fetcher.respond { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return Data("file".utf8)
        }

        await makeDownloader(fetcher, room: 20_000_000).downloadPending()

        #expect(try await store.allAwaitingAttachment(now: TestDate.reference).isEmpty)
    }

    // THREAT-MODEL I6b
    @Test("Several stalled downloads leave the others room")
    func stalledDownloads() async throws {
        let topics = try await addServers(10)
        for (index, topic) in topics.enumerated() { try await receiveFile(in: topic, index) }
        let fetcher = FakeAttachmentFetcher()
        fetcher.stall { $0.host() != "s9.example.com" }
        let downloader = makeDownloader(fetcher, room: AttachmentStorage.totalLimit)

        downloader.requestSweep()

        #expect(try await eventually { try await store.allAwaitingAttachment(now: TestDate.reference).count == 9 })
        for topic in topics { lanes.close(topic.serverID) }
        await downloader.downloadPending()
    }
}

/// How many were inside at once.
private actor Peak {
    private var current = 0
    private(set) var highest = 0
    private(set) var entered = 0
    func enter() {
        current += 1
        entered += 1
        highest = max(highest, current)
    }
    func leave() { current -= 1 }
}
