//
//  MessagePagingTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Scrolling back past a topic's newest page (#23): older pages load from the
/// rows near the end, reloads stay on the pages loaded, and the divider,
/// order and keyboard carry on across a page boundary.
@Suite("Message paging")
@MainActor
struct MessagePagingTests {

    private static let page = MessageListModel.fetchLimit

    // MARK: - Helpers

    /// `count` messages a minute apart, `m0` oldest, all unread unless
    /// `readThrough` marks the oldest up to that one read, with the marker
    /// on it.
    private func makeModel(
        count: Int,
        readThrough: Int? = nil,
        order: MessageOrder = .newestFirst,
        filter: ReadFilter = .all
    ) async throws -> (MessageListModel, SwiftDataStore, SubscriptionSnapshot) {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(count), subscriptionID: subscription.id, advancesSyncMarker: true)
        if let readThrough {
            let read = (0...readThrough).map { id(subscription, $0) }
            try await store.setRead(read, true)
            try await store.advanceLastRead(to: read)
        }
        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.messageOrder = order
        let model = MessageListModel(
            messages: store,
            settings: settings,
            now: { TestDate.reference.addingTimeInterval(86_400) },
            searchDelay: .zero
        )
        model.setReadFilter(filter)
        model.setScope(.subscription(subscription.id))
        return (model, store, subscription)
    }

    private func id(_ subscription: SubscriptionSnapshot, _ index: Int) -> MessageID {
        MessageID(subscriptionID: subscription.id, ntfyID: "m\(index)")
    }

    private func ids(_ model: MessageListModel) -> [String] {
        model.groups.flatMap(\.rows).map(\.message.ntfyID)
    }

    /// The landing's scroll, as the view reports it.
    private func land(_ model: MessageListModel) {
        if let token = model.scrollRequest?.token { model.didLand(token: token) }
    }

    /// Waits for a page the model started on its own.
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Pages

    @Test("Older pages load down to the oldest message")
    func pagesDownToOldest() async throws {
        let count = 2 * Self.page + 205
        let (model, _, _) = try await makeModel(count: count)
        await model.load()
        #expect(model.matchCount == Self.page)
        #expect(model.hasOlderMessages)

        await model.loadOlder()
        #expect(model.matchCount == 2 * Self.page)
        #expect(model.hasOlderMessages)

        await model.loadOlder()
        #expect(model.matchCount == count)
        #expect(!model.hasOlderMessages)
        #expect(ids(model).first == "m\(count - 1)")
        #expect(ids(model).last == "m0")

        // Nothing older: a no-op.
        await model.loadOlder()
        #expect(model.pageCount == 3)
    }

    @Test("A topic of exactly one page has nothing older")
    func exactPage() async throws {
        let (model, _, _) = try await makeModel(count: Self.page)
        await model.load()
        #expect(model.matchCount == Self.page)
        #expect(!model.hasOlderMessages)
    }

    @Test("A row near the older end on screen fetches the next page, after the landing")
    func visibilityFetches() async throws {
        let (model, _, sub) = try await makeModel(count: Self.page + 10)
        await model.load()

        // Seen before the landing's scroll: not the reader's doing.
        model.rowVisibilityChanged(id(sub, 10), isVisible: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.pageCount == 1)

        // The landing ends with it on screen.
        land(model)
        try await waitFor { model.matchCount == Self.page + 10 }
        #expect(model.pageCount == 2)
        #expect(!model.hasOlderMessages)
    }

    @Test("A row far from the older end fetches nothing")
    func farRowFetchesNothing() async throws {
        let (model, _, sub) = try await makeModel(count: Self.page + 10)
        await model.load()
        land(model)
        model.rowVisibilityChanged(id(sub, Self.page), isVisible: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.pageCount == 1)
    }

    // MARK: - Reloads

    @Test("A reload after a streamed message refetches the pages loaded, no more")
    func reloadKeepsPages() async throws {
        let count = 3 * Self.page
        let (model, store, sub) = try await makeModel(count: count)
        await model.load()
        await model.loadOlder()

        let arrival = Sample.message("new", at: TestDate.reference.addingTimeInterval(Double(count) * 60))
        try await store.upsert([arrival], subscriptionID: sub.id, advancesSyncMarker: true)
        await model.load()

        #expect(model.pageCount == 2)
        #expect(model.matchCount == 2 * Self.page)
        #expect(ids(model).first == "new")
        #expect(model.hasOlderMessages)
    }

    @Test("A read-state change redraws its row, cached or not")
    func cachedRowFollowsReadState() async throws {
        let (model, _, _) = try await makeModel(count: 3)
        await model.load()
        let row = try #require(model.groups.first?.rows.first)
        #expect(!row.message.isRead)
        await model.toggleRead(row.message)
        #expect(model.groups.first?.rows.first?.message.isRead == true)
    }

    @Test("A new scope, filter or order goes back to the newest page")
    func resets() async throws {
        let (model, _, _) = try await makeModel(count: 3 * Self.page)
        await model.load()
        await model.loadOlder()
        #expect(model.pageCount == 2)

        model.setReadFilter(.unread)
        await model.load()
        #expect(model.pageCount == 1)
        #expect(model.matchCount == Self.page)

        await model.loadOlder()
        model.requestLanding()
        await model.load()
        #expect(model.pageCount == 1)

        await model.loadOlder()
        model.setScope(.all)
        await model.load()
        #expect(model.pageCount == 1)
    }

    @Test("Searching pages, and says when there are more matches")
    func searchPages() async throws {
        let (model, _, _) = try await makeModel(count: 2 * Self.page + 5)
        model.searchText = "Body"
        await model.load()
        #expect(model.matchCount == Self.page)
        #expect(model.hasOlderMessages)
        await model.loadOlder()
        await model.loadOlder()
        #expect(model.matchCount == 2 * Self.page + 5)
        #expect(!model.hasOlderMessages)
    }

    // MARK: - Order, divider and keyboard

    @Test("Oldest first, older pages go in above, and the top row on screen holds its place")
    func oldestFirstKeepsPlace() async throws {
        let count = Self.page + 20
        let (model, _, sub) = try await makeModel(count: count, order: .oldestFirst)
        await model.load()
        #expect(ids(model).first == "m20")
        #expect(ids(model).last == "m\(count - 1)")
        land(model)

        model.rowVisibilityChanged(id(sub, 30), isVisible: true)
        try await waitFor { !model.hasOlderMessages }
        #expect(ids(model).first == "m0")
        #expect(ids(model).last == "m\(count - 1)")
        #expect(model.scrollRequest?.target == .keep(id(sub, 30)))
    }

    @Test("Newest first, an older page asks for no scroll")
    func newestFirstNoScroll() async throws {
        let (model, _, sub) = try await makeModel(count: Self.page + 20)
        await model.load()
        let landing = model.scrollRequest
        land(model)
        model.rowVisibilityChanged(id(sub, 25), isVisible: true)
        try await waitFor { !model.hasOlderMessages }
        #expect(model.scrollRequest == landing)
    }

    @Test("The divider appears once the page holding the marker loads")
    func dividerOnOlderPage() async throws {
        // The newest page is all new: no divider until read rows are listed.
        let (model, _, sub) = try await makeModel(count: Self.page + 100, readThrough: 49)
        await model.load()
        #expect(model.dividerMessageID == nil)
        await model.loadOlder()
        #expect(model.dividerMessageID == id(sub, 50))
    }

    @Test("Next past the last loaded row needs the older page, in the reading direction only")
    func keyboardAcrossPages() async throws {
        let (model, _, sub) = try await makeModel(count: Self.page + 3)
        await model.load()
        let last = id(sub, 3)
        #expect(model.adjacentMessage(to: last, offset: 1) == nil)
        #expect(model.adjacentNeedsOlderPage(to: last, offset: 1))
        #expect(!model.adjacentNeedsOlderPage(to: id(sub, Self.page + 2), offset: -1))

        await model.loadOlder()
        #expect(model.adjacentMessage(to: last, offset: 1) == id(sub, 2))
        #expect(!model.adjacentNeedsOlderPage(to: id(sub, 0), offset: 1))
    }

    @Test("Oldest first, Previous goes to the older page")
    func keyboardOldestFirst() async throws {
        let (model, _, sub) = try await makeModel(count: Self.page + 3, order: .oldestFirst)
        await model.load()
        #expect(model.adjacentNeedsOlderPage(to: id(sub, 3), offset: -1))
        #expect(!model.adjacentNeedsOlderPage(to: id(sub, Self.page + 2), offset: 1))
    }
}
