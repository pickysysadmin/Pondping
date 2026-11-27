//
//  LastReadMarkerTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The last-read marker (#8): how it advances in the store, where the list
/// draws the divider, and where a visit lands.
@Suite("Last-read marker")
@MainActor
struct LastReadMarkerTests {

    // MARK: - Helpers

    /// Ten messages a minute apart, `m0` oldest. With `markerAt`, the oldest
    /// messages up to that one are read and the marker sits on it.
    private func makeModel(
        markerAt marker: Int? = 4,
        order: MessageOrder = .newestFirst,
        filter: ReadFilter = .all
    ) async throws -> (MessageListModel, SwiftDataStore, SubscriptionSnapshot, MessagePreferences) {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(10), subscriptionID: subscription.id, advancesSyncMarker: true)
        if let marker {
            let read = (0...marker).map { id(subscription, $0) }
            try await store.setRead(read, true)
            try await store.advanceLastRead(to: read)
        }
        let preferences = MessagePreferences(storage: InMemorySettingsStore())
        preferences.order = order
        let model = MessageListModel(
            messages: store,
            preferences: preferences,
            now: { TestDate.reference.addingTimeInterval(3_600) },
            searchDelay: .zero
        )
        model.setReadFilter(filter)
        model.setScope(.subscription(subscription.id))
        return (model, store, subscription, preferences)
    }

    private func id(_ subscription: SubscriptionSnapshot, _ index: Int) -> MessageID {
        MessageID(subscriptionID: subscription.id, ntfyID: "m\(index)")
    }

    private func ids(_ model: MessageListModel) -> [String] {
        model.groups.flatMap(\.rows).map(\.message.ntfyID)
    }

    private func storedMarker(_ store: SwiftDataStore, _ subscription: SubscriptionSnapshot) async throws -> String? {
        try await store.lastReadMarker(for: subscription.id)?.messageID
    }

    // MARK: - Store

    @Test("Advancing moves the marker to the newest message given, with its server time")
    func advanceToNewest() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let messages = Sample.messages(5)
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)

        try await store.advanceLastRead(to: [id(sub, 1), id(sub, 3), id(sub, 2)])

        let marker = try #require(try await store.lastReadMarker(for: sub.id))
        #expect(marker == LastReadMarker(messageID: "m3", time: messages[3].time))
    }

    @Test("The marker never moves backward")
    func forwardOnly() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(5), subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.advanceLastRead(to: [id(sub, 3)])

        try await store.advanceLastRead(to: [id(sub, 1)])

        #expect(try await storedMarker(store, sub) == "m3")
    }

    @Test("Advancing skips ids that aren't stored, and leaves read state alone")
    func advanceSkipsUnknown() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)

        try await store.advanceLastRead(to: [MessageID(subscriptionID: sub.id, ntfyID: "gone")])
        #expect(try await store.lastReadMarker(for: sub.id) == nil)

        try await store.advanceLastRead(to: [id(sub, 2)])
        #expect(try await store.unreadCounts().count(for: sub.id) == 3)
    }

    @Test("Mark all read doesn't pull the marker back behind an opened message")
    func markAllReadForwardOnly() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let messages = Sample.messages(4)
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.advanceLastRead(to: [id(sub, 3)])

        try await store.markAllRead(in: .subscription(sub.id), through: messages[1].time)

        #expect(try await storedMarker(store, sub) == "m3")
    }

    @Test("The marker survives a prune that deletes its message")
    func survivesPrune() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let messages = Sample.messages(3)
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .subscription(sub.id), through: .distantFuture)

        try await store.prune(olderThan: .distantFuture, now: .distantFuture)

        let marker = try #require(try await store.lastReadMarker(for: sub.id))
        #expect(marker.time == messages[2].time)
    }

    // MARK: - Divider

    @Test("The divider sits on the oldest message newer than the marker")
    func dividerPlacement() async throws {
        let (model, _, sub, _) = try await makeModel(markerAt: 4)
        await model.load()
        #expect(model.dividerMessageID == id(sub, 5))
        #expect(model.scrollRequest?.target == .divider)
    }

    @Test("No divider without a marker, or when every listed row is new")
    func noDivider() async throws {
        let (fresh, _, _, _) = try await makeModel(markerAt: nil)
        await fresh.load()
        #expect(fresh.dividerMessageID == nil)
        #expect(fresh.scrollRequest?.target == .top)

        // Unread hides everything behind the marker, so nothing is under it.
        let (unread, _, _, _) = try await makeModel(markerAt: 4, filter: .unread)
        await unread.load()
        #expect(ids(unread) == ["m9", "m8", "m7", "m6", "m5"])
        #expect(unread.dividerMessageID == nil)
    }

    @Test("Nothing new means no divider")
    func caughtUp() async throws {
        let (model, _, _, _) = try await makeModel(markerAt: 9)
        await model.load()
        #expect(model.dividerMessageID == nil)
    }

    @Test("Opening a message moves the stored marker but not this visit's divider")
    func dividerFrozenForVisit() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        await model.load()

        model.open(id(sub, 9))
        await model.settleMarkers()
        await model.load()

        #expect(try await storedMarker(store, sub) == "m9")
        #expect(model.dividerMessageID == id(sub, 5), "still where the reader was")

        // A new visit picks the new marker up.
        model.setScope(.all)
        model.setScope(.subscription(sub.id))
        await model.load()
        #expect(model.dividerMessageID == nil)
    }

    @Test("Mark all read takes the divider away")
    func markAllReadClearsDivider() async throws {
        let (model, _, _, _) = try await makeModel(markerAt: 4)
        await model.load()
        await model.markAllRead()
        #expect(model.dividerMessageID == nil)
    }

    @Test("The Unread view has no divider: markers are per topic")
    func noDividerInUnreadView() async throws {
        let (model, _, _, _) = try await makeModel(markerAt: 4)
        model.setScope(.all)
        await model.load()
        #expect(model.dividerMessageID == nil)
    }

    // MARK: - Seen rows

    @Test("Rows on screen advance the marker once the landing is done, and not before")
    func seenAfterLanding() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        await model.load()
        let token = try #require(model.scrollRequest?.token)

        // Drawn before the landing scrolled: the newest rows, which the
        // reader didn't choose to look at. The landing's own scroll isn't
        // the reader's either.
        model.rowVisibilityChanged(id(sub, 9), isVisible: true)
        model.readerScrolled()
        model.commitSeen()
        await model.settleMarkers()
        #expect(try await storedMarker(store, sub) == "m4")

        // The landing moved the list down to the divider.
        model.rowVisibilityChanged(id(sub, 9), isVisible: false)
        model.rowVisibilityChanged(id(sub, 5), isVisible: true)
        model.rowVisibilityChanged(id(sub, 6), isVisible: true)
        model.didLand(token: token)
        model.readerScrolled()
        model.commitSeen()
        await model.settleMarkers()
        #expect(try await storedMarker(store, sub) == "m6")
    }

    @Test("Rows that were only ever on screen without a scroll aren't seen, even on leaving")
    func noScrollNoSeen() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        model.setScope(.all)
        await model.load()
        model.didLand(token: try #require(model.scrollRequest?.token))
        model.rowVisibilityChanged(id(sub, 9), isVisible: true)

        model.setScope(.subscription(sub.id))
        await model.load()

        #expect(try await storedMarker(store, sub) == "m4")
        #expect(model.dividerMessageID == id(sub, 5), "the launch's Unread view didn't eat the divider")
    }

    @Test("Leaving the scope commits what was on screen")
    func leavingCommits() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        await model.load()
        model.didLand(token: try #require(model.scrollRequest?.token))
        model.readerScrolled()
        model.rowVisibilityChanged(id(sub, 7), isVisible: true)

        model.setScope(.all)
        await model.settleMarkers()

        #expect(try await storedMarker(store, sub) == "m7")
    }

    @Test("A stale landing's acknowledgement doesn't open tracking for a newer one")
    func staleDidLand() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        await model.load()
        let first = try #require(model.scrollRequest?.token)
        model.requestLanding()
        await model.load()

        model.didLand(token: first)
        model.readerScrolled()
        model.rowVisibilityChanged(id(sub, 9), isVisible: true)
        model.commitSeen()
        await model.settleMarkers()
        #expect(try await storedMarker(store, sub) == "m4")
    }

    // MARK: - Landing

    @Test("Sync reloads don't land again, a filter change does")
    func landingOnlyWhenOwed() async throws {
        let (model, _, _, _) = try await makeModel(markerAt: 4)
        await model.load()
        let first = model.scrollRequest
        await model.load()
        #expect(model.scrollRequest == first)

        model.setReadFilter(.unread)
        await model.load()
        #expect(model.scrollRequest != first)
    }

    @Test("A deep link lands on its message, with the divider from before the open")
    func deepLink() async throws {
        let (model, store, sub, _) = try await makeModel(markerAt: 4)
        // `RootView`'s order: land, select, then Pane 2 loads and pushes.
        model.land(on: id(sub, 7))
        await model.load()
        model.open(id(sub, 7))
        await model.settleMarkers()

        #expect(model.scrollRequest?.target == .message(id(sub, 7)))
        #expect(model.dividerMessageID == id(sub, 5))
        #expect(try await storedMarker(store, sub) == "m7")
    }

    @Test("Under Unread, a deep link to a read message still lists it and lands on it")
    func deepLinkUnderUnread() async throws {
        let (model, _, sub, _) = try await makeModel(markerAt: 4, filter: .unread)
        model.land(on: id(sub, 2))
        await model.load()
        #expect(ids(model).contains("m2"))
        #expect(model.scrollRequest?.target == .message(id(sub, 2)))
        // m2 is behind the marker, so now there's something under the line.
        #expect(model.dividerMessageID == id(sub, 5))
    }

    @Test("A deep link to a message that isn't listed falls back to the divider")
    func deepLinkMissing() async throws {
        let (model, _, sub, _) = try await makeModel(markerAt: 4)
        model.land(on: MessageID(subscriptionID: sub.id, ntfyID: "gone"))
        await model.load()
        #expect(model.scrollRequest?.target == .divider)
    }

    // MARK: - Order

    @Test("Oldest first lists the rows in time order, with the same divider")
    func oldestFirst() async throws {
        let (model, _, sub, _) = try await makeModel(markerAt: 4, order: .oldestFirst)
        await model.load()
        #expect(ids(model) == (0..<10).map { "m\($0)" })
        #expect(model.order == .oldestFirst)
        #expect(model.dividerMessageID == id(sub, 5))
    }

    @Test("Oldest first with nothing new lands on the newest message, and with no marker at the top")
    func oldestFirstLandings() async throws {
        let (caughtUp, _, _, _) = try await makeModel(markerAt: 9, order: .oldestFirst)
        await caughtUp.load()
        #expect(caughtUp.scrollRequest?.target == .bottom)

        let (fresh, _, _, _) = try await makeModel(markerAt: nil, order: .oldestFirst)
        await fresh.load()
        #expect(fresh.scrollRequest?.target == .top)
    }

    @Test("The order is a stored preference")
    func orderPersists() {
        let storage = InMemorySettingsStore()
        MessagePreferences(storage: storage).order = .oldestFirst
        #expect(MessagePreferences(storage: storage).order == .oldestFirst)
        #expect(MessagePreferences(storage: InMemorySettingsStore()).order == .newestFirst)
    }

    @Test("Oldest first keeps the newest messages when the list is cut at the limit")
    func oldestFirstKeepsNewest() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let count = MessageListModel.fetchLimit + 5
        try await store.upsert(Sample.messages(count), subscriptionID: sub.id, advancesSyncMarker: true)
        let preferences = MessagePreferences(storage: InMemorySettingsStore())
        preferences.order = .oldestFirst
        let model = MessageListModel(messages: store, preferences: preferences, searchDelay: .zero)
        model.setReadFilter(.all)
        model.setScope(.subscription(sub.id))
        await model.load()
        #expect(ids(model).first == "m5")
        #expect(ids(model).last == "m\(count - 1)")
    }
}
