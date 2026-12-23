//
//  PagedFetchTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// Work on many rows goes through one paging helper, `ModelContext.forEachPage`
/// (#117). See `docs/notes/75-paged-fetches.md`.
@Suite("Paged fetches")
struct PagedFetchTests {

    /// `count` rows in each topic, all with one time, and the same ntfy ids in
    /// every topic: what two topics on a hostile server can look like.
    private func seed(_ context: ModelContext, topics: [UUID], count: Int) throws {
        for topic in topics {
            for index in 0..<count {
                context.insert(Message(subscriptionID: topic, ntfyID: "m\(index)", time: TestDate.reference))
            }
        }
        try context.save()
    }

    private func key(_ row: Message) -> String { "\(row.subscriptionID) \(row.ntfyID)" }

    // MARK: - The helper

    // THREAT-MODEL G6
    @Test("Pages neither skip nor repeat rows with equal times and ids", arguments: [1, 4, 7, 21, 100])
    func equalTimes(size: Int) throws {
        let context = ModelContext(try PondpingSchema.container(.inMemory))
        try seed(context, topics: [UUID(), UUID(), UUID()], count: 7)

        var seen: [String] = []
        let largest = try context.forEachPage(matching: #Predicate<Message> { !$0.isRead }, size: size) {
            seen += $0.map(key)
        }

        #expect(seen.count == 21)
        #expect(Set(seen).count == 21)
        #expect(largest == min(size, 21))
    }

    @Test("Rows deleted while paging, by the body and by the other process, don't shift the pages")
    func deletedWhilePaging() throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let context = ModelContext(try PondpingSchema.container(.file(file.url)))
        let topic = UUID()
        try seed(context, topics: [topic], count: 20)
        // Another container on the file, as the extension is.
        let other = ModelContext(try PondpingSchema.container(.file(file.url)))

        var seen: [String] = []
        var deletedElsewhere: Set<String> = []
        try context.forEachPage(matching: #Predicate<Message> { !$0.isRead }, size: 4) { rows in
            seen += rows.map(\.ntfyID)
            if deletedElsewhere.isEmpty {
                // One already paged past, and one still ahead.
                let ahead = try #require(try other.fetch(FetchDescriptor<Message>()).first { !seen.contains($0.ntfyID) })
                let behind = try #require(try other.fetch(FetchDescriptor<Message>()).first { $0.ntfyID == seen[0] })
                deletedElsewhere = [ahead.ntfyID, behind.ntfyID]
                other.delete(ahead)
                other.delete(behind)
                try other.save()
            } else {
                for row in rows { context.delete(row) }
            }
        }

        #expect(seen.count == 19, "all but the one that went before its page")
        #expect(Set(seen).count == 19)
        // The first page's four, less the one the other process deleted.
        #expect(try ModelContext(context.container).fetchCount(FetchDescriptor<Message>()) == 3)
    }

    @Test("A page's changes are saved before the next, and don't move it")
    func savesEachPage() throws {
        let context = ModelContext(try PondpingSchema.container(.inMemory))
        try seed(context, topics: [UUID()], count: 10)
        let unread = #Predicate<Message> { !$0.isRead }

        var left: [Int] = []
        try context.forEachPage(matching: unread, size: 3) { rows in
            left.append(try ModelContext(context.container).fetchCount(FetchDescriptor(predicate: unread)))
            for row in rows { row.isRead = true }
        }

        #expect(left == [10, 7, 4, 1])
        #expect(!context.hasChanges)
        #expect(try context.fetchCount(FetchDescriptor(predicate: unread)) == 0)
    }

    @Test("A cancel stops between pages with nothing unsaved, unless the work has to finish", arguments: [false, true])
    func cancelled(finishes: Bool) async throws {
        let container = try PondpingSchema.container(.inMemory)
        try seed(ModelContext(container), topics: [UUID()], count: 10)
        let work = Task {
            let context = ModelContext(container)
            defer { #expect(!context.hasChanges) }
            try context.forEachPage(
                matching: #Predicate<Message> { !$0.isRead }, size: 3, finishesIfCancelled: finishes
            ) { rows in
                for row in rows { row.isRead = true }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }

        if finishes {
            try await work.value
        } else {
            await #expect(throws: CancellationError.self) { try await work.value }
        }
        let read = try ModelContext(container).fetchCount(FetchDescriptor<Message>(predicate: #Predicate { $0.isRead }))
        #expect(read == (finishes ? 10 : 3))
    }

    // MARK: - The store

    /// Two topics whose messages share their times and ids, each with a file,
    /// in a store with pages of three.
    private func makeStore(count: Int = 8, downloaded: Bool = true) async throws -> (SwiftDataStore, [UUID]) {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow }, pageSize: 3
        )
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        var topics: [UUID] = []
        for topic in ["a", "b"] {
            let id = try await store.addSubscription(topic: topic, serverID: server.id).id
            topics.append(id)
            try await store.upsert((0..<count).map {
                Sample.message("m\($0)", attachment: NtfyAttachment(name: "a", url: "https://ntfy.example.com/file/m\($0)"))
            }, subscriptionID: id, advancesSyncMarker: true)
            guard downloaded else { continue }
            for index in 0..<count {
                try await store.setAttachmentLocalPath("\(topic)/m\(index)", id: MessageID(subscriptionID: id, ntfyID: "m\(index)"))
            }
        }
        return (store, topics)
    }

    // THREAT-MODEL G6
    @Test("The orphan sweep's paths are all of them, or an error: it deletes every other file")
    func pathsAreAllOrNothing() async throws {
        let (store, _) = try await makeStore()
        #expect(try await store.attachmentLocalPaths().count == 16)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.attachmentLocalPaths()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test("Paths cleared across pages are only the ones named")
    func clearsNamedPaths() async throws {
        let (store, _) = try await makeStore()
        try await store.clearAttachmentLocalPaths(["a/m0", "a/m7", "b/m3"])
        let left = try await store.attachmentLocalPaths()
        #expect(left.count == 13)
        #expect(left.isDisjoint(with: ["a/m0", "a/m7", "b/m3"]))
    }

    @Test("Turning Sync Deletes off drops every queued delete, even if cancelled, and keeps the tombstones")
    func dropsQueuedDeletes() async throws {
        let (store, topics) = try await makeStore()
        let ids = (0..<8).map { MessageID(subscriptionID: topics[0], ntfyID: "m\($0)") }
        _ = try await store.deleteMessages(ids, sendsToServer: true)
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 100, excluding: []).count == 8)

        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.removeAllPendingDeletes()
        }.value

        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 100, excluding: []).isEmpty)
        #expect(try await store.tombstoneCount() == 8)
    }

    @Test("Delete All Read returns every file and leaves every tombstone it owes, whatever the page size")
    func deletesAcrossPages() async throws {
        let (store, topics) = try await makeStore()
        try await store.markAllRead(in: .all, through: .distantFuture)

        let removed = try await store.deleteAllRead()

        #expect(removed.messageCount == 16)
        #expect(Set(removed.attachmentLocalPaths).count == 16)
        // At the marker's own time, so only a tombstone keeps them out.
        for topic in topics {
            let again = try await store.upsert(
                (0..<8).map { Sample.message("m\($0)") }, subscriptionID: topic, advancesSyncMarker: true
            )
            #expect(again.inserted.isEmpty)
        }
    }

    @Test("Search and the download queue page past two topics' messages with one time and id")
    func orderedPagesShareTies() async throws {
        let (store, _) = try await makeStore(downloaded: false)
        var seen: [MessageID] = []
        for offset in stride(from: 0, to: 16, by: 3) {
            seen += try await store.messagesAwaitingAttachment(in: nil, now: TestDate.reference, offset: offset, limit: 3).items.map(\.id)
        }
        #expect(seen.count == 16)
        #expect(Set(seen).count == 16)

        let found = try await store.messages(matching: MessageQuery(searchText: "Body")).map(\.id)
        #expect(found.count == 16)
        #expect(Set(found).count == 16)
    }

    @Test("A query that names no limit still has one")
    func queriesHaveALimit() {
        #expect(MessageQuery().limit == RetentionRules.defaultMessagesPerTopic)
    }
}

extension SwiftDataStore {
    fileprivate func tombstoneCount() throws -> Int {
        try modelContext.fetchCount(FetchDescriptor<DeletedMessage>())
    }
}
