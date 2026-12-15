//
//  PriorityInboxTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Priority inboxes under Unread (#41): the store's scope, count and
/// mark-all-read, the muted-topic rule, the settings, and the restore.
@Suite("Priority inboxes")
struct PriorityInboxTests {

    // MARK: - Helpers

    /// Two topics on one server. `noisy` is muted.
    private struct Setup {
        let store: SwiftDataStore
        let quiet: SubscriptionSnapshot
        let noisy: SubscriptionSnapshot
    }

    private func makeSetup() async throws -> Setup {
        let (store, quiet) = try await makeStoreWithSubscription(topic: "quiet")
        let noisy = try await store.addSubscription(topic: "noisy", serverID: quiet.serverID)
        try await store.setMuted(true, subscriptionID: noisy.id)
        return Setup(store: store, quiet: quiet, noisy: noisy)
    }

    private func message(_ id: String, priority: Int?, minute: Double) -> NtfyMessage {
        NtfyMessage(
            id: id,
            time: TestDate.reference.addingTimeInterval(minute * 60),
            event: .message,
            topic: "t",
            title: id,
            message: "Body",
            priority: priority
        )
    }

    /// quiet: u1 (5), h1 (4), d1 (no priority, stored as 3), u2 (5, newest)
    /// noisy: u3 (5), l1 (2)
    private func seed(_ setup: Setup) async throws {
        try await setup.store.upsert([
            message("u1", priority: 5, minute: 0),
            message("h1", priority: 4, minute: 1),
            message("d1", priority: nil, minute: 2),
            message("u2", priority: 5, minute: 5),
        ], subscriptionID: setup.quiet.id, advancesSyncMarker: true)
        try await setup.store.upsert([
            message("u3", priority: 5, minute: 3),
            message("l1", priority: 2, minute: 4),
        ], subscriptionID: setup.noisy.id, advancesSyncMarker: true)
    }

    // MARK: - Store

    @Test("An inbox lists its priority from every topic, newest first")
    func inboxListsItsPriority() async throws {
        let setup = try await makeSetup()
        try await seed(setup)

        let urgent = try await setup.store.messages(matching: MessageQuery(scope: .priority(5), unreadOnly: true))
        #expect(urgent.map(\.ntfyID) == ["u2", "u3", "u1"])

        // A message with no priority is ntfy's default, 3.
        let normal = try await setup.store.messages(matching: MessageQuery(scope: .priority(3)))
        #expect(normal.map(\.ntfyID) == ["d1"])
    }

    @Test("Muted topics stay out of an inbox unless included, and Unread keeps counting them")
    func mutedTopicsRule() async throws {
        let setup = try await makeSetup()
        try await seed(setup)
        let store = setup.store

        let without = try await store.messages(matching: MessageQuery(scope: .priority(5), includesMutedTopics: false))
        #expect(without.map(\.ntfyID) == ["u2", "u1"])
        #expect(try await store.unreadCount(priority: 5, includingMuted: false) == 2)

        let with = try await store.messages(matching: MessageQuery(scope: .priority(5), includesMutedTopics: true))
        #expect(with.map(\.ntfyID) == ["u2", "u3", "u1"])
        #expect(try await store.unreadCount(priority: 5, includingMuted: true) == 3)

        // A priority only a muted topic has is empty without it.
        #expect(try await store.unreadCount(priority: 2, includingMuted: false) == 0)

        // Unread is unchanged by #41: every topic, muted or not.
        #expect(try await store.unreadCounts().total == 6)
        let unread = try await store.messages(matching: MessageQuery(scope: .all, unreadOnly: true))
        #expect(unread.count == 6)
    }

    @Test("An inbox's count follows reading")
    func countFollowsReading() async throws {
        let setup = try await makeSetup()
        try await seed(setup)

        try await setup.store.setRead(MessageID(subscriptionID: setup.quiet.id, ntfyID: "u1"), true)

        #expect(try await setup.store.unreadCount(priority: 5, includingMuted: false) == 1)
        let counts = try await setup.store.unreadCounts()
        #expect(counts.total == 5)
        #expect(counts.count(for: setup.quiet.id) == 3)
    }

    @Test("Mark all read in an inbox reads only that priority, and skips muted topics when they're left out")
    func markAllReadInInbox() async throws {
        let setup = try await makeSetup()
        try await seed(setup)
        let store = setup.store

        try await store.markAllRead(
            in: .priority(5),
            includingMuted: false,
            through: TestDate.reference.addingTimeInterval(10 * 60)
        )

        let unread = try await store.messages(matching: MessageQuery(scope: .all, unreadOnly: true))
        // u1 and u2 read; the muted topic's u3, and the other priorities, not.
        #expect(Set(unread.map(\.ntfyID)) == ["h1", "d1", "u3", "l1"])
    }

    @Test("Mark all read in an inbox moves a topic's marker only as far as that priority's newest")
    func markAllReadMarker() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert([
            message("u1", priority: 5, minute: 0),
            message("h1", priority: 4, minute: 1),
        ], subscriptionID: sub.id, advancesSyncMarker: true)

        try await store.markAllRead(in: .priority(5), includingMuted: true, through: TestDate.reference.addingTimeInterval(600))

        let marker = try await store.lastReadMarker(for: sub.id)
        #expect(marker?.messageID == "u1")
        // So the unread High message is still new since the marker.
        let high = try #require(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: "h1")))
        #expect(marker.map { $0.isNew(high) } == true)
    }

    @Test("Mark all read in Unread still reads muted topics")
    func markAllReadUnreadUnchanged() async throws {
        let setup = try await makeSetup()
        try await seed(setup)

        try await setup.store.markAllRead(in: .all, through: TestDate.reference.addingTimeInterval(600))

        #expect(try await setup.store.unreadCounts().total == 0)
    }

    // MARK: - Settings

    @Test("Every inbox is off by default, and muted topics are left out")
    func settingsDefaults() {
        let settings = AppSettings(storage: InMemorySettingsStore())
        #expect(settings.priorityInboxes.isEmpty)
        #expect(settings.enabledPriorityInboxes.isEmpty)
        #expect(settings.priorityInboxesIncludeMuted == false)
    }

    @Test("Inbox toggles persist, and list Urgent first")
    func settingsPersist() {
        let storage = InMemorySettingsStore()
        let first = AppSettings(storage: storage)
        first.setPriorityInbox(.low, enabled: true)
        first.setPriorityInbox(.urgent, enabled: true)
        first.setPriorityInbox(.high, enabled: true)
        first.setPriorityInbox(.high, enabled: false)
        first.priorityInboxesIncludeMuted = true

        let second = AppSettings(storage: storage)
        #expect(second.enabledPriorityInboxes == [.urgent, .low])
        #expect(second.priorityInboxesIncludeMuted)
    }

    @Test("A stored set skips what it doesn't recognise")
    func storedSetDecoding() {
        #expect(PriorityInbox.inboxes(from: "5,9,x,1") == [.urgent, .min])
        #expect(PriorityInbox.string(from: [.min, .urgent, .default]) == "5,3,1")
        #expect(PriorityInbox.inboxes(from: "") == [])
    }

    // MARK: - Session and restore

    @Test("A priority inbox survives the session round trip, and only 1–5 decode")
    func sessionEncoding() {
        #expect(ReadingSessionStore.string(from: .priority(4)) == "priority:4")
        #expect(ReadingSessionStore.scope(from: "priority:4") == .priority(4))
        #expect(ReadingSessionStore.scope(from: "priority:0") == nil)
        #expect(ReadingSessionStore.scope(from: "priority:6") == nil)
        #expect(ReadingSessionStore.scope(from: "priority:") == nil)
    }

    @Test("A turned-off inbox falls back to Unread, a missing topic to the launch state")
    func fallback() {
        #expect(RootView.fallback(from: .priority(5)) == .all)
        #expect(RootView.fallback(from: .subscription(UUID())) == nil)
    }

    // MARK: - Sidebar

    @Test("The sidebar counts only the enabled inboxes, and names only them as restorable")
    @MainActor
    func sidebarCounts() async throws {
        let setup = try await makeSetup()
        try await seed(setup)
        let settings = AppSettings(storage: InMemorySettingsStore())
        let sidebar = SidebarModel(subscriptions: setup.store, messages: setup.store, settings: settings)

        await sidebar.load()
        #expect(sidebar.priorityUnread.isEmpty)
        #expect(!sidebar.contains(.priority(5)))

        settings.setPriorityInbox(.urgent, enabled: true)
        settings.setPriorityInbox(.low, enabled: true)
        await sidebar.load()
        #expect(sidebar.unreadCount(for: .urgent) == 2)
        // Low's only message is in the muted topic.
        #expect(sidebar.unreadCount(for: .low) == 0)
        #expect(sidebar.unreadCount(for: .high) == 0)
        #expect(sidebar.contains(.priority(5)))
        #expect(!sidebar.contains(.priority(4)))
        // Unread's total is what it always was.
        #expect(sidebar.totalUnread == 6)

        settings.priorityInboxesIncludeMuted = true
        await sidebar.load()
        #expect(sidebar.unreadCount(for: .urgent) == 3)
        #expect(sidebar.unreadCount(for: .low) == 1)
    }

    @Test("An inbox row speaks its name and count")
    func rowLabel() {
        #expect(SubscriptionSidebarView.accessibilityLabel(title: PriorityInbox.urgent.title, count: 3, isMuted: false) == "Urgent, 3 unread")
    }

    // MARK: - Message list

    @Test("The list in an inbox counts and marks read by the muted setting")
    @MainActor
    func listModel() async throws {
        let setup = try await makeSetup()
        try await seed(setup)
        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.setPriorityInbox(.urgent, enabled: true)
        let model = MessageListModel(messages: setup.store, settings: settings)

        model.setScope(.priority(5))
        await model.load()
        #expect(model.scopeUnreadCount == 2)
        #expect(model.groups.flatMap(\.rows).map(\.message.ntfyID) == ["u2", "u1"])

        settings.priorityInboxesIncludeMuted = true
        await model.load()
        #expect(model.scopeUnreadCount == 3)

        settings.priorityInboxesIncludeMuted = false
        await model.load()
        await model.markAllRead()
        #expect(model.scopeUnreadCount == 0)
        // The muted topic's Urgent message was out of view, so it's unread.
        #expect(try await setup.store.unreadCount(priority: 5, includingMuted: true) == 1)
    }
}
