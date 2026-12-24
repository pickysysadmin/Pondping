//
//  SharedSequenceTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// From the fifth security audit (#124): work a server could grow by putting
/// many rows in one sequence, by leaving many notifications delivered, or by
/// filling a topic a reader then searches. Each test is named after its
/// finding, and counts rows or chunks rather than timing anything. See
/// `docs/notes/80-shared-sequences.md`.
@Suite("Shared sequences and bounded reads")
struct SharedSequenceTests {

    /// Small, so a few dozen rows take several pages.
    private nonisolated static let pageSize = 10

    /// Seconds after the fixtures' first message.
    private nonisolated static func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + seconds)) }
    private nonisolated static func at(_ seconds: Int) -> Int { 1_700_000_000 + seconds }

    private func makeStore() async throws -> (SwiftDataStore, UUID) {
        let container = try PondpingSchema.container(.inMemory)
        let store = SwiftDataStore(
            modelContainer: container, alerted: nil, now: { TestDate.storeNow }, pageSize: Self.pageSize
        )
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        return (store, try await store.addSubscription(topic: "alerts", serverID: server.id).id)
    }

    /// What a store from before #124 can hold: `count` separate messages in
    /// sequence `s`, one a second, `r0` the oldest.
    private func seedSharing(_ store: SwiftDataStore, topic: UUID, count: Int) throws {
        let context = ModelContext(store.modelContainer)
        for index in 0..<count {
            context.insert(Message(
                subscriptionID: topic, ntfyID: "r\(index)", sequenceID: "s", time: Self.date(index),
                body: "body \(index)", attachmentURL: "https://ntfy.example.com/file/\(index)",
                attachmentLocalPath: "files/\(index)"
            ))
        }
        try context.save()
    }

    /// As another process would see them, keyed by ntfy id.
    private func rows(_ store: SwiftDataStore) throws -> [String: Message] {
        Dictionary(
            try ModelContext(store.modelContainer).fetch(FetchDescriptor<Message>()).map { ($0.ntfyID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - F-4cf7161758

    // THREAT-MODEL I6d
    @Test("F-4cf7161758: stored messages sent again under one sequence keep their own", arguments: [true, false])
    func F_4cf7161758_redeliveryKeepsSequence(inOneBatch: Bool) async throws {
        let (store, topic) = try await makeStore()
        let first = (0..<30).map { ntfyEvent("m\($0)", time: Self.at($0)) }
        let again = (0..<30).map { ntfyEvent("m\($0)", sequenceID: "x", time: Self.at($0)) }
        if inOneBatch {
            try await store.upsert(first + again, subscriptionID: topic, advancesSyncMarker: true)
        } else {
            try await store.upsert(first, subscriptionID: topic, advancesSyncMarker: true)
            try await store.upsert(again, subscriptionID: topic, advancesSyncMarker: true)
        }

        #expect(try rows(store).values.allSatisfy { $0.sequenceID == $0.ntfyID })

        // So an event for that sequence finds none of them.
        try await store.upsert([ntfyEvent("u", sequenceID: "x", time: Self.at(40))], subscriptionID: topic, advancesSyncMarker: true)
        try await store.deleteMessages(deletedAt: ["x": Self.date(50)], subscriptionID: topic)

        #expect(try rows(store).count == 30)
    }

    // THREAT-MODEL G6
    @Test("F-4cf7161758: an update reads rows that share a sequence in pages, and rewrites only the newest")
    func F_4cf7161758_updateInPages() async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 35)

        let update = ntfyEvent("u", sequenceID: "s", time: Self.at(100), message: "resolved")
        try await store.upsert([update], subscriptionID: topic, advancesSyncMarker: false)

        #expect(await store.largestSequencePage == Self.pageSize)
        let rows = try rows(store)
        #expect(rows.count == 35, "no message is removed")
        #expect(rows["r34"] == nil, "the newest was rewritten")
        let updated = try #require(rows["u"])
        // The lookup read six columns. Nothing else of the row may be left over
        // from the message before.
        #expect(updated.body == "resolved")
        #expect(updated.sequenceID == "s")
        #expect(updated.time == Self.date(100))
        #expect(updated.attachmentURL == nil)
        #expect(updated.attachmentLocalPath == nil)
        #expect(rows["r0"]?.body == "body 0")
        #expect(rows["r33"]?.attachmentLocalPath == "files/33")
    }

    @Test("F-4cf7161758: a message older than the newest row of a shared sequence isn't stored")
    func F_4cf7161758_newestDecides() async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 35)

        try await store.upsert([ntfyEvent("old", sequenceID: "s", time: Self.at(33))], subscriptionID: topic, advancesSyncMarker: false)

        #expect(try rows(store).count == 35)
        #expect(try rows(store)["old"] == nil)
    }

    // THREAT-MODEL G6
    @Test("F-4cf7161758: a server's delete of a shared sequence goes in pages, up to its own time")
    func F_4cf7161758_deleteInPages() async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 35)

        let result = try await store.deleteMessages(deletedAt: ["s": Self.date(29)], subscriptionID: topic)

        #expect(await store.largestSequencePage == Self.pageSize)
        #expect(result.messageCount == 30)
        #expect(Set(result.attachmentLocalPaths) == Set((0..<30).map { "files/\($0)" }))
        #expect(Set(try rows(store).keys) == Set((30..<35).map { "r\($0)" }), "published after the delete")
        // The tombstone holds the newest deleted before the delete, across pages.
        let tombstones = try ModelContext(store.modelContainer).fetch(FetchDescriptor<DeletedMessage>())
        #expect(tombstones.map(\.ntfyID) == ["r28"])
    }

    // THREAT-MODEL G6
    @Test("F-4cf7161758: a server's clear of a shared sequence goes in pages, up to its own time")
    func F_4cf7161758_clearInPages() async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 35)

        try await store.markRead(clearedAt: ["s": Self.date(29)], subscriptionID: topic)

        #expect(await store.largestSequencePage == Self.pageSize)
        let read = try rows(store).values.filter(\.isRead).map(\.ntfyID)
        #expect(Set(read) == Set((0..<30).map { "r\($0)" }))
    }

    @Test("F-4cf7161758: undo puts back a message deleted from a shared sequence", arguments: ["r0", "r4"])
    func F_4cf7161758_undo(deletedID: String) async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 5)

        let deleted = try await store.deleteMessages([MessageID(subscriptionID: topic, ntfyID: deletedID)], sendsToServer: false)
        try await store.restore(deleted)

        #expect(Set(try rows(store).keys) == Set((0..<5).map { "r\($0)" }))
    }

    @Test("F-4cf7161758: deleting one of a shared sequence doesn't ask the server to delete them all")
    func F_4cf7161758_noServerDelete() async throws {
        let (store, topic) = try await makeStore()
        try seedSharing(store, topic: topic, count: 2)
        func queued() async throws -> [String] {
            try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).map(\.sequenceID)
        }

        _ = try await store.deleteMessages([MessageID(subscriptionID: topic, ntfyID: "r0")], sendsToServer: true)
        #expect(try await queued() == [])

        // The last one is the sequence, so it goes to the server as any does.
        _ = try await store.deleteMessages([MessageID(subscriptionID: topic, ntfyID: "r1")], sendsToServer: true)
        #expect(try await queued() == ["s"])
    }

    // MARK: - X-013681d439

    @Test("X-013681d439: read states come from two columns, a batch at a time")
    func X_013681d439_readStates() async throws {
        let (store, topic) = try await makeStore()
        try await store.upsert(Sample.messages(1_200), subscriptionID: topic, advancesSyncMarker: true)
        let ids = (0..<1_200).map { MessageID(subscriptionID: topic, ntfyID: "m\($0)") }
        try await store.setRead(Array(ids.prefix(7)), true)

        let states = try await store.readStates(of: Set(ids))

        #expect(states.count == 1_200)
        #expect(states.values.filter { $0 }.count == 7)
        #expect(await store.largestReadStateBatch == 500)
        #expect(SwiftDataStore.readStateDescriptor(["m0"], subscriptionID: topic).propertiesToFetch == [\.ntfyID, \.isRead])
    }

    // MARK: - F-4565774dd9

    /// Three chunks of matching messages, a second apart or all in one.
    private func makeSearchStore(sameTime: Bool = false) async throws -> (SwiftDataStore, UUID, MessageQuery) {
        let (store, topic) = try await makeStore()
        let context = ModelContext(store.modelContainer)
        for index in 0..<2_500 {
            context.insert(Message(
                subscriptionID: topic, ntfyID: "m\(index)", time: Self.date(sameTime ? 0 : index), body: "needle"
            ))
        }
        try context.save()
        return (store, topic, MessageQuery(scope: .subscription(topic), searchText: "needle"))
    }

    @Test("F-4565774dd9: a cancelled search stops at the next chunk")
    func F_4565774dd9_cancel() async throws {
        let (store, _, query) = try await makeSearchStore()
        // From inside the search's own task.
        await store.observeSearchChunks { _ in withUnsafeCurrentTask { $0?.cancel() } }

        let search = Task { try await store.messages(matching: query) }

        await #expect(throws: CancellationError.self) { try await search.value }
        #expect(await store.searchChunksRun == 1)
    }

    /// What another caller saw of a search it got in the middle of.
    private nonisolated final class Seen: @unchecked Sendable {
        var work: Task<Int, Error>?
    }

    enum Change: CaseIterable { case store, delete }

    @Test("F-4565774dd9: other work runs between chunks, without repeating or losing a row", arguments: Change.allCases)
    func F_4565774dd9_yields(change: Change) async throws {
        let (store, topic, query) = try await makeSearchStore()
        let seen = Seen()
        await store.observeSearchChunks { chunk in
            guard chunk == 1 else { return }
            seen.work = Task(priority: .high) {
                let chunksSoFar = await store.searchChunksRun
                switch change {
                case .store:
                    // Newer than everything, so at an offset the rest would shift down.
                    let new = (0..<5).map { ntfyEvent("new\($0)", time: Self.at(10_000 + $0), message: "needle") }
                    try await store.upsert(new, subscriptionID: topic, advancesSyncMarker: false)
                case .delete:
                    // Already searched, so at an offset the rest would shift up.
                    let gone = (2_495..<2_500).map { MessageID(subscriptionID: topic, ntfyID: "m\($0)") }
                    _ = try await store.deleteMessages(gone, sendsToServer: false)
                }
                return chunksSoFar
            }
            // Holds the store until that task is waiting for it.
            Thread.sleep(forTimeInterval: 0.3)
        }

        let results = try await store.messages(matching: query)

        #expect(try await seen.work?.value == 1, "it ran after the first chunk")
        #expect(await store.searchChunksRun == 3)
        #expect(results.map(\.ntfyID) == (0..<2_500).reversed().map { "m\($0)" })
    }

    @Test("F-4565774dd9: chunks of messages that share one time neither skip nor repeat")
    func F_4565774dd9_equalTimes() async throws {
        let (store, _, query) = try await makeSearchStore(sameTime: true)

        let results = try await store.messages(matching: query)

        #expect(results.count == 2_500)
        #expect(Set(results.map(\.id)).count == 2_500)
    }

    /// The next chunk's predicate wraps the scope's, which wraps another when
    /// muted topics are left out. SwiftData can fail to translate one only
    /// when it runs.
    @Test("F-4565774dd9: later chunks work in every scope", arguments: [MessageScope.all, .priority(3)], [true, false])
    func F_4565774dd9_scopes(scope: MessageScope, unreadOnly: Bool) async throws {
        let (store, _, _) = try await makeSearchStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.org"), authKind: .none, usesRelay: true)
        let muted = try await store.addSubscription(topic: "noise", serverID: server.id).id
        try await store.setMuted(true, subscriptionID: muted)
        try await store.upsert([ntfyEvent("muted", message: "needle")], subscriptionID: muted, advancesSyncMarker: false)

        let results = try await store.messages(matching: MessageQuery(
            scope: scope, unreadOnly: unreadOnly, includesMutedTopics: false, searchText: "needle"
        ))

        #expect(results.count == 2_500)
        #expect(Set(results.map(\.id)).count == 2_500)
        #expect(await store.searchChunksRun == 3)
    }

    @Test("F-4565774dd9: a search the reader typed past changes nothing in the list")
    @MainActor
    func F_4565774dd9_listKeepsNewer() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: subscription.id, advancesSyncMarker: true)
        let model = MessageListModel(messages: store, searchDelay: .zero)
        model.setScope(.subscription(subscription.id))
        await model.load()
        let before = model.groups

        model.searchText = "nothing matches this"
        let stale = Task { await model.load() }
        stale.cancel()
        await stale.value

        #expect(model.groups == before)
        #expect(model.failure == nil)
    }
}
