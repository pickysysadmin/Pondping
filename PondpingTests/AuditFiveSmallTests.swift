//
//  AuditFiveSmallTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// The seven small fixes left from the fifth security audit (#127). Named after
/// its finding ids.
@Suite("Audit 5 small fixes", .serialized)
@MainActor
struct AuditFiveSmallTests {

    static let suite = "ca.pickysysadmin.Pondping.auditFiveSmallTests"

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot
    let backups: SubscriptionSnapshot

    init() async throws {
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        backups = try await store.addSubscription(topic: "backups", serverID: server.id)
    }

    // MARK: Helpers

    private func unread(_ topic: SubscriptionSnapshot) async throws -> Int {
        try await store.unreadCounts().count(for: topic.id)
    }

    private func ids(_ topic: SubscriptionSnapshot) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription(topic.id))).map(\.id.ntfyID))
    }

    private func fill() async throws {
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
    }

    /// A list that has loaded `alerts`.
    private func loadedList(settings: AppSettings? = nil) async throws -> MessageListModel {
        try await fill()
        let model = MessageListModel(messages: store, settings: settings, searchDelay: .zero)
        model.setScope(.subscription(alerts.id))
        await model.load()
        return model
    }

    // MARK: F-e080133a7b: Mark All as Read's cutoffs belong to one scope

    // THREAT-MODEL I5
    @Test("F-e080133a7b: a topic that hasn't loaded yet can't be marked with the last one's cutoffs (#127)")
    func f_e080133a7b_beforeLoad() async throws {
        let model = try await loadedList()
        #expect(model.scopeUnreadCount == 2)

        model.setScope(.subscription(backups.id))

        #expect(model.scopeUnreadCount == 0, "the button is disabled")
        #expect(model.markAllChoice == nil)
        await model.markAllRead()
        #expect(try await unread(alerts) == 2)
        #expect(try await unread(backups) == 1)
    }

    // THREAT-MODEL I5
    @Test("F-e080133a7b: a confirmation opened on one topic marks nothing once another is shown (#127)")
    func f_e080133a7b_openConfirmation() async throws {
        let model = try await loadedList()
        let choice = try #require(model.markAllChoice)

        model.setScope(.subscription(backups.id))
        await model.load()
        await model.markAllRead(choice)

        #expect(try await unread(alerts) == 2)
        #expect(try await unread(backups) == 1)
    }

    // THREAT-MODEL I5
    @Test("F-e080133a7b: a load that was cancelled leaves nothing to mark for the new topic (#127)")
    func f_e080133a7b_cancelledLoad() async throws {
        let model = try await loadedList()

        model.setScope(.subscription(backups.id))
        model.searchText = "body"
        let stale = Task { await model.load() }
        stale.cancel()
        await stale.value

        #expect(model.markAllChoice == nil)
        await model.markAllRead()
        #expect(try await unread(alerts) == 2)
        #expect(try await unread(backups) == 1)
    }

    // THREAT-MODEL I5
    @Test("F-e080133a7b: an inbox's cutoffs don't outlive the muted-topics setting they were read under (#127)")
    func f_e080133a7b_mutedSetting() async throws {
        try await fill()
        try await store.setMuted(true, subscriptionID: backups.id)
        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.priorityInboxesIncludeMuted = true
        let model = MessageListModel(messages: store, settings: settings, searchDelay: .zero)
        model.setScope(.priority(3))
        await model.load()
        #expect(model.scopeUnreadCount == 3)

        settings.priorityInboxesIncludeMuted = false
        await model.markAllRead()

        #expect(try await unread(backups) == 1, "the muted topic isn't in the inbox any more")
    }

    // THREAT-MODEL I5
    @Test("F-e080133a7b: what arrived while the confirmation was open stays unread (#127)")
    func f_e080133a7b_arrivalUnderConfirmation() async throws {
        let model = try await loadedList()
        let choice = try #require(model.markAllChoice)
        try await store.upsert(
            [ntfyEvent("late", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true
        )
        await model.load()

        await model.markAllRead(choice)

        #expect(try await unread(alerts) == 1)
        #expect(try await store.message(id: MessageID(subscriptionID: alerts.id, ntfyID: "late"))?.isRead == false)
    }

    // MARK: F-e44f590a26: an import never renames

    private func manager(_ sync: SyncEngine) -> SubscriptionManager {
        SubscriptionManager(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            makeAPI: stub.factory, sync: sync
        )
    }

    private func engine(
        serverDeadline: Duration = SyncEngine.serverDeadline, retryDelays: [Duration] = []
    ) -> SyncEngine {
        SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            serverDeadline: serverDeadline, retryDelays: retryDelays
        )
    }

    // THREAT-MODEL I28
    @Test("F-e44f590a26: a topic subscribed to while the import runs keeps the reader's name (#127)")
    func f_e44f590a26_importKeepsName() async throws {
        let store = store
        let serverID = server.id
        // While the import is checking access, after its list was read.
        stub.pollGate = { poll in
            if poll.topics == ["deploys"], poll.since == .latest {
                _ = try await store.addSubscription(topic: "deploys", serverID: serverID, displayName: "Mine")
            }
        }
        let entries = ["deploys", "fresh"].map {
            NtfyAccount.Entry(baseURL: "https://ntfy.example.com", topic: $0, displayName: "Theirs")
        }

        let failures = try await manager(engine()).importTopics(entries, serverID: server.id)

        #expect(failures.isEmpty)
        let names = Dictionary(
            uniqueKeysWithValues: try await store.subscriptions().map { ($0.topic, $0.customDisplayName) }
        )
        #expect(names["deploys"] == "Mine")
        #expect(names["fresh"] == "Theirs", "a topic the import adds still takes the account's name")
    }

    // MARK: X-e53574e9e9: a topic that isn't refused any more rejoins the stream

    @Test("X-e53574e9e9: a refresh that clears a topic's 403 reopens the stream with it, once (#127)",
          .timeLimit(.minutes(1)))
    func x_e53574e9e9_rejoinsStream() async throws {
        stub.pollHandler = { poll in
            if poll.topics == ["alerts"] { throw NtfyError.unauthorized(status: 403) }
            return []
        }
        let engine = engine()
        await engine.startLive()
        stub.send(.failed(.unauthorized(status: 403)))
        #expect(await eventually { stub.streams.count == 2 })
        #expect(stub.streams.last?.topics == ["backups"])

        // Still refused: the same topics, so the stream is left alone.
        await engine.refresh()
        #expect(stub.streams.count == 2)

        stub.pollHandler = { _ in [] }
        await engine.refresh()
        #expect(stub.streams.count == 3)
        #expect(stub.streams.last?.topics == ["alerts", "backups"])
        #expect(engine.holdsOutbox(of: alerts.id), "closed again until the new stream has caught up (#123)")

        await engine.refresh()
        #expect(stub.streams.count == 3, "nothing changed")
        engine.stopLive()
    }

    // MARK: X-588bfb5c95: the stream's own catch-up has a deadline

    // THREAT-MODEL I6b
    @Test("X-588bfb5c95: a topic that never finishes doesn't hold back the others' live messages (#127)",
          .timeLimit(.minutes(1)))
    func x_588bfb5c95_liveMessagesFlow() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        // `alerts` answers, and `backups`, polled after it, never does.
        stub.pollGate = { poll in
            if poll.topics == ["backups"] { try await Task.sleep(for: .seconds(3600)) }
        }
        let engine = engine(serverDeadline: .milliseconds(300))
        await engine.startLive()

        stub.send(.connected)
        stub.send(.message(ntfyEvent("live", topic: "backups", time: 1_700_000_100)))

        #expect(await eventually(timeout: .seconds(10)) { (try? await ids(backups)) == ["live"] })
        #expect(try await store.lastMessageID(for: backups.id) == nil, "a cut-off topic's marker doesn't move")
        #expect(!engine.holdsOutbox(of: alerts.id), "the finished topic's rows may go")
        #expect(engine.holdsOutbox(of: backups.id), "the cut-off topic's still wait")
        engine.stopLive()
    }

    // THREAT-MODEL I6b
    @Test("X-588bfb5c95: a topic that fills the deadline doesn't keep the ones after it from being polled (#127)",
          .timeLimit(.minutes(1)))
    func x_588bfb5c95_laterTopicsArePolled() async throws {
        // The first topic never answers.
        stub.pollGate = { poll in
            if poll.topics == ["alerts"] { try await Task.sleep(for: .seconds(3600)) }
        }
        let engine = engine(serverDeadline: .milliseconds(300), retryDelays: [.milliseconds(20)])
        await engine.startLive()

        stub.send(.connected)

        #expect(await eventually(timeout: .seconds(10)) { !engine.holdsOutbox(of: backups.id) })
        #expect(engine.holdsOutbox(of: alerts.id))
        engine.stopLive()
    }

    // MARK: F-c58bb4623e: Mark as Read doesn't wait for a slow server

    // THREAT-MODEL I6b
    @Test("F-c58bb4623e: Mark as Read on a notification returns while the server is still taking the clear (#127)",
          .timeLimit(.minutes(2)))
    func f_c58bb4623e_markReadDoesNotWait() async throws {
        let environment = AppEnvironment(location: .inMemory, defaultsSuite: Self.suite, makeAPI: stub.factory)
        let server = try await environment.store.addServer(
            try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true
        )
        let topic = try await environment.store.addSubscription(topic: "alerts", serverID: server.id)
        try await environment.store.upsert(
            [ntfyEvent("m1", time: Int(Date.now.timeIntervalSince1970) - 60)],
            subscriptionID: topic.id, advancesSyncMarker: true
        )
        // Caught up, so the clear may go at once.
        await environment.sync.refresh()
        stub.sendGate = { _ in try await Task.sleep(for: .seconds(3600)) }
        environment.markReadSendLimit = .milliseconds(200)

        let started = ContinuousClock.now
        await environment.handle(.markRead(MessageID(subscriptionID: topic.id, ntfyID: "m1")))

        #expect(ContinuousClock.now - started < .seconds(10), "not the 30 s the send may take")
        #expect(stub.clears.map(\.sequenceID) == ["m1"], "the send had started")
        #expect(try await environment.store.pendingClears(limit: 10).count == 1, "still queued")
    }

    // MARK: F-5f08ac5a5c: overtaken older-page loads don't add pages

    private static let page = MessageListModel.fetchLimit

    /// `alerts` with two and a half pages, the first on screen.
    private func pagedList() async throws -> MessageListModel {
        try await store.upsert(
            Sample.messages(Self.page * 2 + 200), subscriptionID: alerts.id, advancesSyncMarker: true
        )
        let model = MessageListModel(messages: store, searchDelay: .zero)
        model.setReadFilter(.all)
        model.setScope(.subscription(alerts.id))
        await model.load()
        if let token = model.scrollRequest?.token { model.didLand(token: token) }
        return model
    }

    @Test("F-5f08ac5a5c: an older page overtaken by an arrival doesn't ask for another (#127)", .timeLimit(.minutes(1)))
    func f_5f08ac5a5c_overtaken() async throws {
        let model = try await pagedList()
        let edge = try #require(model.rowIDs.last)

        // The older page's load ends only once an arrival's has started, and
        // the arrival's only after that, so the older one is overtaken.
        var loads = 0
        model.willApplyLoad = {
            loads += 1
            if loads == 1 {
                while loads < 2 { await Task.yield() }
            } else if loads == 2 {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }

        // The older end comes on screen, and a message arrives while its page
        // is being fetched.
        model.rowVisibilityChanged(edge, isVisible: true)
        while loads == 0 { await Task.yield() }
        await model.load()
        try await Task.sleep(for: .milliseconds(500))

        #expect(loads == 2, "the overtaken load didn't try again")
        #expect(model.pageCount == 2)
        #expect(model.rowIDs.count == Self.page * 2)
        model.willApplyLoad = nil

        // The arrivals have stopped, and scrolling on still fetches the next.
        model.rowVisibilityChanged(edge, isVisible: false)
        model.rowVisibilityChanged(try #require(model.rowIDs.last), isVisible: true)
        #expect(await eventually(timeout: .seconds(10)) { model.rowIDs.count == Self.page * 2 + 200 })
    }

    @Test("F-5f08ac5a5c: a page that never arrived isn't added to (#127)", .timeLimit(.minutes(1)))
    func f_5f08ac5a5c_notArrived() async throws {
        let model = try await pagedList()
        model.searchText = "body"
        let older = Task { await model.loadOlder() }
        while model.pageCount == 1 { await Task.yield() }
        older.cancel()
        await older.value
        #expect(model.rowIDs.count == Self.page)

        await model.loadOlder()

        #expect(model.pageCount == 2)
        #expect(model.rowIDs.count == Self.page * 2)
    }

    // MARK: X-2a73824d0e: the stand-in for a store that won't open

    /// An app whose store won't open: its path is inside a plain file.
    private func brokenEnvironment(
        makePush: (@MainActor (SwiftDataStore) -> PushRegistrar)? = nil,
        files: AttachmentFiles? = nil,
        updateBadge: (@MainActor () async -> Void)? = nil
    ) throws -> AppEnvironment {
        let file = FileManager.default.temporaryDirectory.appending(path: "AuditFive-\(UUID().uuidString)")
        try Data("not a folder".utf8).write(to: file)
        let environment = AppEnvironment(
            location: .file(file.appending(path: "store.sqlite")), defaultsSuite: Self.suite, makeAPI: stub.factory,
            makePush: makePush, attachmentFiles: files, updateBadge: updateBadge
        )
        try FileManager.default.removeItem(at: file)
        #expect(environment.startupFailure != nil, "the reader is told")
        return environment
    }

    private var saved: UserDefaultsSettingsStore {
        get throws { try #require(UserDefaultsSettingsStore(suiteName: Self.suite)) }
    }

    // THREAT-MODEL G7
    @Test("X-2a73824d0e: a store that won't open doesn't have its attachment files swept (#127)")
    func x_2a73824d0e_attachments() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "AuditFive-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Attachments/\(alerts.id.uuidString)/m1/log.txt")
        func write() throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: file)
            // Older than the sweep's grace for files just installed.
            try FileManager.default.setAttributes(
                [.modificationDate: Date.now.addingTimeInterval(-3_600)], ofItemAtPath: file.path(percentEncoded: false)
            )
        }
        func exists() -> Bool { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }
        try write()

        await (try brokenEnvironment(files: AttachmentFiles(root: root))).startAttachments()
        #expect(exists())

        // The control: with a store that opened and has no such message, it goes.
        let good = AppEnvironment(
            location: .inMemory, defaultsSuite: Self.suite, makeAPI: stub.factory,
            attachmentFiles: AttachmentFiles(root: root)
        )
        await good.startAttachments()
        #expect(!exists())
    }

    // THREAT-MODEL G7
    @Test("X-2a73824d0e: a store that won't open keeps the critical-alert opt-ins and what's saved about topics (#127)")
    func x_2a73824d0e_savedTopicState() async throws {
        ExtensionPreferences(storage: try saved).setCriticalAlerts(true, subscriptionID: alerts.id)
        MissedMessages(storage: try saved).note(alerts.id)
        ReadingSessionStore(storage: try saved).setScope(.subscription(alerts.id))
        let environment = try brokenEnvironment()

        await environment.arrivalReload()
        // Loads the topics, none, which forgets the notices of the rest.
        await environment.sync.refresh()
        // As `RootView` does with a topic it can't find.
        environment.readingSession.setScope(nil)

        #expect(ExtensionPreferences(storage: try saved).criticalAlertTopics == [alerts.id])
        #expect(MissedMessages(storage: try saved).topics == [alerts.id])
        #expect(ReadingSessionStore(storage: try saved).load().scope == .subscription(alerts.id))
    }

    // THREAT-MODEL G7
    @Test("X-2a73824d0e: a launch in front with the stand-in sends the relay nothing (#127)", .timeLimit(.minutes(1)))
    func x_2a73824d0e_relay() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.install { _ in .status(204) }
        let storage = InMemorySettingsStore()
        let environment = try brokenEnvironment(makePush: { fallback in
            let session = StubURLProtocol.makeSession()
            return PushRegistrar(
                subscriptions: fallback, relayURL: { URL(string: "https://relay.example.com")! },
                makeClient: { RelayClient(baseURL: $0, session: session) }, storage: storage
            )
        })

        await environment.push.didRegister(deviceToken: Data(repeating: 1, count: 32))
        await environment.arrivalReload()
        await environment.push.storeDidChange()
        await environment.push.relayURLDidChange()

        #expect(StubURLProtocol.requests.isEmpty)
        #expect(environment.push.status == .failed(PushRegistrar.storeUnavailableMessage))
    }

    // THREAT-MODEL G7
    @Test("X-2a73824d0e: a launch with the stand-in leaves the badge and delivered notifications alone (#127)")
    func x_2a73824d0e_badge() async throws {
        var updates = 0
        let broken = try brokenEnvironment(updateBadge: { updates += 1 })
        await broken.refreshBadge()
        await broken.arrivalReload()
        await broken.extensionDidChangeStore()
        #expect(updates == 0)

        let good = AppEnvironment(
            location: .inMemory, defaultsSuite: Self.suite, makeAPI: stub.factory, updateBadge: { updates += 1 }
        )
        await good.refreshBadge()
        #expect(updates == 1)
    }
}
