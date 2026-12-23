//
//  DeleteMessageTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// Deleting a single message (#42): the store's tombstones and restore, sync
/// and push not bringing a deleted message back, the server-delete outbox,
/// and `MessageDeleter`'s undo window.
@MainActor
@Suite("Delete a message")
struct DeleteMessageTests {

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

    private func ids(_ subscription: SubscriptionSnapshot? = nil) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery(scope: .subscription((subscription ?? alerts).id))).map(\.ntfyID))
    }

    /// Gives a stored alerts message an attachment, downloaded to
    /// `files/<id>.png`.
    private func attachFile(to ntfyID: String) async throws {
        let time = try #require(try await store.message(id: id(ntfyID))).time
        let attachment = NtfyAttachment(name: "\(ntfyID).png", url: "https://ntfy.example.com/file/\(ntfyID).png")
        try await store.upsert([Sample.message(ntfyID, at: time, attachment: attachment)], subscriptionID: alerts.id, advancesSyncMarker: false)
        try await store.setAttachmentLocalPath("files/\(ntfyID).png", id: id(ntfyID))
    }

    private func makeEngine() -> SyncEngine {
        SyncEngine(subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory)
    }

    /// Everything still queued for the server, whenever it was deleted.
    private func queued() async throws -> [String] {
        try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 1000).map(\.sequenceID)
    }

    /// A server that hands back everything it has after the `since=` id, or
    /// everything for `since=all`, as ntfy's cache does.
    private func serve(_ cache: [NtfyMessage]) {
        stub.pollHandler = { poll in
            switch poll.since {
            case .id(let marker):
                guard let index = cache.firstIndex(where: { $0.id == marker }) else { return cache }
                return Array(cache[(index + 1)...])
            default:
                return cache
            }
        }
    }

    // MARK: - The store

    @Test("Deleting removes the rows and hands them back whole")
    func deleteRemoves() async throws {
        try await store.upsert(
            [ntfyEvent("a1", sequenceID: "s1"), ntfyEvent("a2", time: 1_700_000_100)],
            subscriptionID: alerts.id, advancesSyncMarker: true
        )
        try await store.setRead([id("a1")], true)
        try await attachFile(to: "a1")

        let deleted = try await store.deleteMessages([id("a1"), id("gone")], sendsToServer: false)

        #expect(deleted.ids == [id("a1")], "an id that isn't stored is skipped")
        #expect(deleted.removal.attachmentLocalPaths == ["files/a1.png"], "the file waits for the caller")
        #expect(try await ids() == ["a2"])
        #expect(try await queued().isEmpty, "local only")
    }

    @Test("An undo puts the row back as it was, read state, file and all")
    func restoreRoundTrip() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.setRead([id("a1")], true)
        try await attachFile(to: "a1")
        let before = try #require(try await store.message(id: id("a1")))

        let deleted = try await store.deleteMessages([id("a1")], sendsToServer: true)
        try await store.restore(deleted)

        #expect(try await store.message(id: id("a1")) == before)
        #expect(try await queued().isEmpty, "the server delete is taken back with it")
    }

    @Test("An undo after an update came through doesn't make the sequence two rows")
    func restoreSkipsReplacedSequence() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let deleted = try await store.deleteMessages([id("a1")], sendsToServer: false)
        try await store.upsert([ntfyEvent("a2", sequenceID: "s1", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)

        try await store.restore(deleted)

        #expect(try await ids() == ["a2"])
    }

    @Test("With Sync Deletes on, the delete is queued for the server, newest first")
    func queuesServerDelete() async throws {
        try await store.upsert(
            [ntfyEvent("a1", sequenceID: "s1"), ntfyEvent("a2", time: 1_700_000_100)],
            subscriptionID: alerts.id, advancesSyncMarker: true
        )

        _ = try await store.deleteMessages([id("a1"), id("a2")], sendsToServer: true)

        #expect(try await queued() == ["a2", "s1"], "by sequence, newest message first")
        #expect(try await store.pendingDeletes(deletedBefore: .distantPast, limit: 10).isEmpty,
                "nothing deleted before the cutoff")
    }

    @Test("Unsubscribing drops the topic's tombstones and queued deletes")
    func unsubscribeDrops() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages([id("a1"), id("b1", in: backups)], sendsToServer: true)

        try await store.deleteSubscription(id: alerts.id)

        #expect(try await queued() == ["b1"])
    }

    @Test("A store written by the second schema opens, and gains the tombstones")
    func migratesFromV2() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let subscriptionID = UUID()
        do {
            let v2 = try ModelContainer(
                for: Schema(versionedSchema: PondpingSchemaV2.self),
                configurations: ModelConfiguration(url: file.url, cloudKitDatabase: .none)
            )
            let context = ModelContext(v2)
            context.insert(PondpingSchemaV3.Message(subscriptionID: subscriptionID, ntfyID: "old", time: TestDate.reference))
            context.insert(PendingClear(subscriptionID: subscriptionID, sequenceID: "old", messageTime: TestDate.reference))
            try context.save()
        }

        let store = try file.makeStore()

        #expect(try await store.pendingClears(limit: 10).count == 1, "V2's rows survive")
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).isEmpty)
    }

    // MARK: - Not coming back (the issue's trap)

    @Test("A deleted newest message, delivered by push, isn't fetched again by the next catch-up")
    func pushedNewestStaysDeleted() async throws {
        let cache = [ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)]
        serve(cache)
        try await store.upsert([cache[0]], subscriptionID: alerts.id, advancesSyncMarker: true)
        // The extension's fetch, which never moves the marker (#4).
        try await store.upsert([cache[1]], subscriptionID: alerts.id, advancesSyncMarker: false)

        _ = try await store.deleteMessages([id("a2")], sendsToServer: false)
        await makeEngine().refresh()

        #expect(stub.polls.first { $0.topics == ["alerts"] }?.since == .id("a1"), "the marker was behind it")
        #expect(try await ids() == ["a1"])
    }

    @Test("Deleting a topic's only message doesn't let the next catch-up refill it")
    func onlyMessageStaysDeleted() async throws {
        let cache = [ntfyEvent("a1")]
        serve(cache)
        // A push-only topic: never caught up, so the next poll is since=all.
        try await store.upsert(cache, subscriptionID: alerts.id, advancesSyncMarker: false)

        _ = try await store.deleteMessages([id("a1")], sendsToServer: false)
        await makeEngine().refresh()
        await makeEngine().refresh()

        #expect(try await ids().isEmpty)
    }

    @Test("A deleted newest message stays gone, and a push for another message doesn't bring it back")
    func newestStaysDeletedAcrossPushes() async throws {
        let cache = [ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100), ntfyEvent("a3", time: 1_700_000_200)]
        serve(Array(cache.prefix(2)))
        await makeEngine().refresh()

        _ = try await store.deleteMessages([id("a2")], sendsToServer: false)
        // A push for the next message, then a late, duplicate push for the
        // deleted one.
        try await store.upsert([cache[2]], subscriptionID: alerts.id, advancesSyncMarker: false)
        let late = try await store.upsert([cache[1]], subscriptionID: alerts.id, advancesSyncMarker: false)
        serve(cache)
        await makeEngine().refresh()

        #expect(late.inserted.isEmpty, "the extension sees nothing new to show")
        #expect(try await ids() == ["a1", "a3"])
    }

    @Test("An update published after the delete is new content, and comes through")
    func laterUpdateComesThrough() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: false)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: false)

        serve([ntfyEvent("a1", sequenceID: "s1"), ntfyEvent("a2", sequenceID: "s1", time: 1_700_000_100)])
        await makeEngine().refresh()

        #expect(try await ids() == ["a2"])
    }

    @Test("A tombstone goes once the marker has passed it, unless its server delete is still queued")
    func tombstonesExpire() async throws {
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: false)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: false)
        _ = try await store.deleteMessages([id("a2")], sendsToServer: true)

        try await store.upsert([ntfyEvent("a3", time: 1_700_000_200)], subscriptionID: alerts.id, advancesSyncMarker: true)

        // Past the marker, a1's tombstone goes; being behind the marker is
        // what keeps it out now (#84).
        let tombstones = try ModelContext(store.modelContainer).fetch(FetchDescriptor<DeletedMessage>())
        #expect(tombstones.map(\.ntfyID) == ["a2"], "a2's tombstone stays while its delete is queued")
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: false)
        try await store.upsert([ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: false)

        #expect(try await ids() == ["a3"])
    }

    @Test("Retention leaves a tombstone for a pruned message the marker hasn't passed")
    func retentionLeavesTombstone() async throws {
        let cache = [ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)]
        serve(cache)
        try await store.upsert([cache[0]], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([cache[1]], subscriptionID: alerts.id, advancesSyncMarker: false)
        try await store.setRead([id("a1"), id("a2")], true)

        try await store.deleteAllRead()
        await makeEngine().refresh()

        #expect(try await ids().isEmpty)
    }

    // MARK: - The server outbox

    private func makeSender(
        enabled: @escaping @MainActor () -> Bool = { true },
        now: @escaping @Sendable () -> Date = { .distantFuture }
    ) -> OutboxSender {
        OutboxSender.deleteSync(
            subscriptions: store,
            messages: store,
            credentials: EphemeralCredentialStore(),
            makeAPI: stub.factory,
            isEnabled: enabled,
            undoWindow: .seconds(10),
            now: now,
            retryDelays: [.seconds(3600)]
        )
    }

    @Test("A queued delete is sent once the undo window has passed, and only then")
    func sendsAfterWindow() async throws {
        try await store.upsert([ntfyEvent("a1", sequenceID: "s1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: true)

        await makeSender(now: { .now }).send()
        #expect(stub.deletes.isEmpty, "still inside the window")

        await makeSender(now: { .now.addingTimeInterval(11) }).send()
        #expect(stub.deletes == [StubNtfyAPI.Delete(server: "https://ntfy.example.com", topic: "alerts", sequenceID: "s1")])
        #expect(try await queued().isEmpty)
    }

    @Test("A sent delete leaves its tombstone, so the server's cache still can't bring it back")
    func sentKeepsTombstone() async throws {
        serve([ntfyEvent("a1")])
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: false)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: true)

        await makeSender().send()
        await makeEngine().refresh()

        #expect(stub.deletes.count == 1)
        #expect(try await ids().isEmpty)
    }

    @Test("Read-only credentials and old servers end a delete without retrying")
    func refusalsFinish() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages([id("a1"), id("b1", in: backups)], sendsToServer: true)
        stub.deleteHandler = { delete in
            if delete.topic == "alerts" { throw NtfyError.unauthorized(status: 403) }
            throw NtfyError.httpFailure(status: 404)
        }
        let sender = makeSender()

        await sender.send()

        #expect(try await queued().isEmpty)
        #expect(!sender.isRetryScheduled)
    }

    @Test("No network keeps the queue and schedules a retry")
    func offlineRetries() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: true)
        stub.deleteHandler = { _ in throw URLError(.notConnectedToInternet) }
        let sender = makeSender()

        await sender.send()

        #expect(try await queued() == ["a1"])
        #expect(sender.isRetryScheduled)
    }

    // THREAT-MODEL I6a
    @Test("F-95a04306b9: one server's retryable refusal doesn't hold up another server's deletes")
    func F_95a04306b9_otherServersStillDelete() async throws {
        let hostile = try await store.addServer(try NtfyServerURL("https://hostile.example.com"), authKind: .none, usesRelay: true)
        let flood = try await store.addSubscription(topic: "flood", serverID: hostile.id)
        let year3000 = 32_503_680_000
        let count = OutboxSender.batchSize + 5
        try await store.upsert(
            (0..<count).map { ntfyEvent("h\($0)", topic: "flood", time: year3000 + $0) },
            subscriptionID: flood.id, advancesSyncMarker: true
        )
        try await store.upsert([ntfyEvent("b1", topic: "backups")], subscriptionID: backups.id, advancesSyncMarker: true)
        _ = try await store.deleteMessages(
            (0..<count).map { id("h\($0)", in: flood) } + [id("b1", in: backups)], sendsToServer: true
        )
        stub.deleteHandler = { delete in
            if delete.server == "https://hostile.example.com" { throw NtfyError.httpFailure(status: 429) }
        }
        let sender = makeSender()

        await sender.send()

        #expect(stub.deletes.filter { $0.topic == "flood" }.count == 1)
        #expect(stub.deletes.contains(StubNtfyAPI.Delete(server: "https://ntfy.example.com", topic: "backups", sequenceID: "b1")))
        #expect(try await queued().count == count)
        #expect(sender.isRetryScheduled)
    }

    @Test("Switched off, the queue is emptied without sending, and the tombstones stay")
    func switchedOff() async throws {
        serve([ntfyEvent("a1")])
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: false)
        _ = try await store.deleteMessages([id("a1")], sendsToServer: true)

        await makeSender(enabled: { false }).send()
        await makeEngine().refresh()

        #expect(stub.deletes.isEmpty)
        #expect(try await queued().isEmpty)
        #expect(try await ids().isEmpty)
    }

    // MARK: - The undo window

    /// A deleter whose window closes only when the test says so.
    private final class Window: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.withLock { continuations.append(continuation) }
            }
        }

        func close() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { continuations.removeAll() }
                return continuations
            }
            waiting.forEach { $0.resume() }
        }
    }

    private final class Recorder {
        var reloads = 0
        var removedFiles: [String] = []
        var serverSends = 0
    }

    private func makeDeleter(window: Window, recorder: Recorder, sendsToServer: Bool = false) -> MessageDeleter {
        MessageDeleter(
            messages: store,
            sendsToServer: { sendsToServer },
            didChangeStore: { recorder.reloads += 1 },
            removeFiles: { recorder.removedFiles += $0.attachmentLocalPaths },
            sendServerDeletes: { recorder.serverSends += 1 },
            sleep: { _ in await window.wait() }
        )
    }

    /// Deletes inside an undo group of the test's own, closed straight
    /// away. A window's undo manager groups by event, and closes the group
    /// when the run loop turns, long before a reader can undo; a test would
    /// otherwise check `canUndo` while the group is still open.
    private func delete(_ ids: [MessageID], with deleter: MessageDeleter, undoManager: UndoManager) async -> Bool {
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        let deleted = await deleter.delete(ids, undoManager: undoManager)
        undoManager.endUndoGrouping()
        return deleted
    }

    @Test("A delete reloads at once, and an undo in the window puts it back")
    func undoInWindow() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await attachFile(to: "a1")
        let window = Window()
        let recorder = Recorder()
        let deleter = makeDeleter(window: window, recorder: recorder)
        let undoManager = UndoManager()

        #expect(await delete([id("a1")], with: deleter, undoManager: undoManager))
        #expect(try await ids().isEmpty)
        #expect(recorder.reloads == 1)
        #expect(deleter.undoable?.count == 1)
        #expect(undoManager.canUndo, "a shake or ⌘Z can take it back")
        #expect(undoManager.undoActionName == "Delete Message")

        await deleter.undo()

        #expect(try await ids() == ["a1"])
        #expect(deleter.undoable == nil)
        #expect(!undoManager.canUndo)
        #expect(recorder.removedFiles.isEmpty, "the restored row still points at its file")
        #expect(recorder.reloads == 2)
    }

    @Test("The system's undo (shake, ⌘Z) restores the message too")
    func undoManagerUndoes() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let deleter = makeDeleter(window: Window(), recorder: Recorder())
        let undoManager = UndoManager()
        _ = await delete([id("a1")], with: deleter, undoManager: undoManager)

        undoManager.undo()

        #expect(try await eventually { try await ids() == ["a1"] })
        #expect(deleter.undoable == nil)
    }

    @Test("When the window closes, the files go, the undo goes, and the server delete is sent")
    func windowCloses() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await attachFile(to: "a1")
        let window = Window()
        let recorder = Recorder()
        let deleter = makeDeleter(window: window, recorder: recorder, sendsToServer: true)
        let undoManager = UndoManager()
        _ = await delete([id("a1")], with: deleter, undoManager: undoManager)
        #expect(try await queued() == ["a1"])

        window.close()

        #expect(await eventually { recorder.serverSends == 1 })
        #expect(recorder.removedFiles == ["files/a1.png"])
        #expect(deleter.undoable == nil)
        #expect(!undoManager.canUndo)
        await deleter.undo()
        #expect(try await ids().isEmpty, "too late to undo")
    }

    @Test("A second delete closes the first's window: only the last can be undone")
    func secondDeleteCommitsFirst() async throws {
        try await store.upsert([ntfyEvent("a1"), ntfyEvent("a2", time: 1_700_000_100)], subscriptionID: alerts.id, advancesSyncMarker: true)
        try await attachFile(to: "a1")
        let recorder = Recorder()
        let deleter = makeDeleter(window: Window(), recorder: recorder)

        await deleter.delete([id("a1")], undoManager: nil)
        await deleter.delete([id("a2")], undoManager: nil)
        await deleter.undo()

        #expect(recorder.removedFiles == ["files/a1.png"])
        #expect(try await ids() == ["a2"])
    }

    @Test("Leaving the app closes the window but leaves the server delete to wait it out")
    func commitKeepsServerDeleteWaiting() async throws {
        try await store.upsert([ntfyEvent("a1")], subscriptionID: alerts.id, advancesSyncMarker: true)
        let recorder = Recorder()
        let deleter = makeDeleter(window: Window(), recorder: recorder, sendsToServer: true)
        await deleter.delete([id("a1")], undoManager: nil)

        deleter.commit()

        #expect(deleter.undoable == nil)
        #expect(recorder.serverSends == 0, "the outbox sends it once the window has passed")
        #expect(try await queued() == ["a1"])
    }
}
