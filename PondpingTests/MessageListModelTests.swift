//
//  MessageListModelTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Pane 2's model (#7): the filter, search, the sticky message, toggling
/// read and mark all read. Adapted from Pondscroll's `ArticleListModel` tests.
@Suite("Message list model")
@MainActor
struct MessageListModelTests {

    private func makeModel(messageCount: Int = 5) async throws -> (MessageListModel, SwiftDataStore, SubscriptionSnapshot) {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(messageCount), subscriptionID: subscription.id, advancesSyncMarker: true)
        let model = MessageListModel(
            messages: store,
            now: { TestDate.reference.addingTimeInterval(3_600) },
            searchDelay: .zero
        )
        model.setScope(.subscription(subscription.id))
        return (model, store, subscription)
    }

    private func ids(_ model: MessageListModel) -> [String] {
        model.groups.flatMap(\.rows).map(\.message.ntfyID)
    }

    @Test("Loads newest first, with the scope's unread count")
    func loads() async throws {
        let (model, _, _) = try await makeModel()
        await model.load()
        #expect(ids(model) == ["m4", "m3", "m2", "m1", "m0"])
        #expect(model.scopeUnreadCount == 5)
        #expect(model.hasLoaded)
    }

    @Test("The Unread filter hides read messages, and All shows them")
    func filter() async throws {
        let (model, store, subscription) = try await makeModel()
        try await store.setRead(MessageID(subscriptionID: subscription.id, ntfyID: "m2"), true)
        await model.load()
        #expect(!ids(model).contains("m2"))
        model.setReadFilter(.all)
        await model.load()
        #expect(ids(model).contains("m2"))
        #expect(model.scopeUnreadCount == 4)
    }

    @Test("The filter is written to the session and read back by the next model")
    func filterPersists() async throws {
        let (store, _) = try await makeStoreWithSubscription()
        let session = ReadingSessionStore(storage: InMemorySettingsStore())
        MessageListModel(messages: store, session: session).setReadFilter(.all)
        #expect(MessageListModel(messages: store, session: session).readFilter == .all)
    }

    @Test("A message opened and then read stays listed under Unread until another is opened")
    func stickyMessage() async throws {
        let (model, store, subscription) = try await makeModel()
        let opened = MessageID(subscriptionID: subscription.id, ntfyID: "m2")
        model.open(opened)
        try await store.setRead(opened, true)
        await model.load()
        #expect(ids(model) == ["m4", "m3", "m2", "m1", "m0"], "spliced back where it was")
        #expect(model.scopeUnreadCount == 4)

        model.open(MessageID(subscriptionID: subscription.id, ntfyID: "m4"))
        await model.load()
        #expect(!ids(model).contains("m2"))
    }

    @Test("Changing scope clears the sticky message")
    func scopeClearsSticky() async throws {
        let (model, _, subscription) = try await makeModel()
        model.open(MessageID(subscriptionID: subscription.id, ntfyID: "m2"))
        #expect(model.setScope(.all))
        #expect(model.stickyMessageID == nil)
        #expect(!model.setScope(.all), "the same scope again isn't a change")
    }

    @Test("Search matches title or body, ignoring case, and reports a match count")
    func search() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert([
            Sample.message("a", at: TestDate.reference, title: "Disk FULL", body: "x"),
            Sample.message("b", at: TestDate.reference.addingTimeInterval(60), title: nil, body: "the disk is fine"),
            Sample.message("c", at: TestDate.reference.addingTimeInterval(120), title: "Door", body: "opened"),
        ], subscriptionID: subscription.id, advancesSyncMarker: true)
        let model = MessageListModel(messages: store, searchDelay: .zero)
        model.searchText = "  disk "
        model.searchTextChanged()
        await model.pendingSearch?.value
        #expect(ids(model) == ["b", "a"])
        #expect(model.matchCount == 2)
        #expect(model.scopeUnreadCount == 3, "the header's count ignores the search")
    }

    @Test("Toggling read flips one message")
    func toggleRead() async throws {
        let (model, store, subscription) = try await makeModel()
        await model.load()
        let row = try #require(model.groups.first?.rows.first)
        await model.toggleRead(row.message)
        #expect(try await store.message(id: row.id)?.isRead == true)
        #expect(model.scopeUnreadCount == 4)
        _ = subscription
    }

    @Test("Mark all read stops at the newest message the list had loaded")
    func markAllReadUsesLoadedCutoff() async throws {
        let (model, store, subscription) = try await makeModel()
        await model.load()
        // Arrives after the list drew, so the reader never saw it.
        try await store.upsert(
            [Sample.message("late", at: TestDate.reference.addingTimeInterval(1_000))],
            subscriptionID: subscription.id,
            advancesSyncMarker: true
        )
        await model.markAllRead()
        #expect(model.scopeUnreadCount == 1)
        #expect(ids(model) == ["late"])
    }

    @Test("Mark all read drops the sticky message, so Unread empties")
    func markAllReadClearsSticky() async throws {
        let (model, _, subscription) = try await makeModel()
        model.open(MessageID(subscriptionID: subscription.id, ntfyID: "m4"))
        await model.load()
        await model.markAllRead()
        #expect(model.stickyMessageID == nil)
        #expect(model.groups.isEmpty)
    }

    @Test("Each load bumps the revision the detail view watches")
    func revision() async throws {
        let (model, _, _) = try await makeModel()
        let before = model.revision
        await model.load()
        await model.load()
        #expect(model.revision == before + 2)
    }
}

@Suite("Message search in the store")
struct MessageSearchStoreTests {

    @Test("The limit applies after the search, so a late match isn't cut")
    func limitAfterSearch() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        var messages = Sample.messages(10)
        messages[0] = Sample.message("needle", at: TestDate.reference.addingTimeInterval(-60), title: "Needle")
        try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
        let found = try await store.messages(matching: MessageQuery(searchText: "needle", limit: 3))
        #expect(found.map(\.ntfyID) == ["needle"])
    }

    /// The reader sees ⚠️ for `warning` and the word for `db-01`, and may
    /// type either, or the name ntfy's docs give the emoji (#146).
    @Test("A search finds tags, shown as words or as emoji, by name or by the emoji (#146)", arguments: [
        ("db-01", ["both"]), ("DB-", ["both"]), ("warning", ["both", "emoji"]), ("Warn", ["both", "emoji"]),
        ("⚠️", ["both", "emoji"]), ("⚠", ["both", "emoji"]), ("cafe", ["accent"]), ("🎉", []), ("tag", []),
    ])
    func tags(search: String, expected: [String]) async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert([
            Sample.message("none"),
            Sample.message("emoji", tags: ["Warning"]),
            Sample.message("both", tags: ["warning", "db-01"]),
            Sample.message("accent", tags: ["café"]),
        ], subscriptionID: subscription.id, advancesSyncMarker: true)
        let found = try await store.messages(matching: MessageQuery(searchText: search))
        #expect(Set(found.map(\.ntfyID)) == Set(expected))
    }

    @Test("Tag matches join title and body ones, newest first, and the limit still applies after (#146)")
    func tagsWithTitleAndBody() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        let start = TestDate.reference
        try await store.upsert([
            Sample.message("body", at: start, body: "The pump stopped"),
            Sample.message("title", at: start + 60, title: "Pump"),
            Sample.message("tag", at: start + 120, tags: ["pump", "pumphouse"]),
        ] + Sample.messages(10, from: start + 180), subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(try await store.messages(matching: MessageQuery(searchText: "pump")).map(\.ntfyID) == ["tag", "title", "body"])
        #expect(try await store.messages(matching: MessageQuery(searchText: "pump", limit: 1)).map(\.ntfyID) == ["tag"])
    }

    @Test("A blank search is no search")
    func blankSearch() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(try await store.messages(matching: MessageQuery(searchText: "   ")).count == 3)
    }
}
