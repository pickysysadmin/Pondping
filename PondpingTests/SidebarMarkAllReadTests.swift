//
//  SidebarMarkAllReadTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Mark All as Read from the sidebar (#62): a topic, a server and an inbox,
/// through `AllReadMarker`, the path Pane 2's bar shares.
@Suite("Mark all as read from the sidebar")
struct SidebarMarkAllReadTests {

    /// Server one has `quiet` and the muted `noisy`. Server two has `other`.
    private struct Setup {
        let store: SwiftDataStore
        let settings: AppSettings
        let sidebar: SidebarModel
        let list: MessageListModel
        let marker: AllReadMarker
        let quiet: SubscriptionSnapshot
        let noisy: SubscriptionSnapshot
        let other: SubscriptionSnapshot

        func unread(_ subscription: SubscriptionSnapshot) async throws -> Int {
            try await store.unreadCounts().count(for: subscription.id)
        }

        func isRead(_ subscription: SubscriptionSnapshot, _ ntfyID: String) async throws -> Bool {
            try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: ntfyID))).isRead
        }
    }

    private func message(_ id: String, priority: Int? = nil, minute: Double) -> NtfyMessage {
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

    /// quiet: q1 (5), q2 (3), q3 (5, newest)
    /// noisy: n1 (5), n2 (2)
    /// other: o1 (5)
    private func makeSetup() async throws -> Setup {
        let (store, quiet) = try await makeStoreWithSubscription(topic: "quiet")
        let noisy = try await store.addSubscription(topic: "noisy", serverID: quiet.serverID)
        try await store.setMuted(true, subscriptionID: noisy.id)
        let otherServer = try await store.addServer(
            try NtfyServerURL("https://ntfy.other.example"),
            authKind: .none,
            usesRelay: true
        )
        let other = try await store.addSubscription(topic: "other", serverID: otherServer.id)

        try await store.upsert([
            message("q1", priority: 5, minute: 0),
            message("q2", minute: 1),
            message("q3", priority: 5, minute: 5),
        ], subscriptionID: quiet.id, advancesSyncMarker: true)
        try await store.upsert([
            message("n1", priority: 5, minute: 3),
            message("n2", priority: 2, minute: 4),
        ], subscriptionID: noisy.id, advancesSyncMarker: true)
        try await store.upsert([message("o1", priority: 5, minute: 2)], subscriptionID: other.id, advancesSyncMarker: true)

        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.setPriorityInbox(.urgent, enabled: true)
        let sidebar = SidebarModel(subscriptions: store, messages: store, settings: settings)
        let list = MessageListModel(messages: store, settings: settings, searchDelay: .zero)
        let marker = AllReadMarker(
            subscriptions: store,
            messages: store,
            settings: settings,
            sidebar: sidebar,
            messageList: list
        )
        await sidebar.load()
        return Setup(
            store: store, settings: settings, sidebar: sidebar, list: list, marker: marker,
            quiet: quiet, noisy: noisy, other: other
        )
    }

    // MARK: - Topic

    @Test("A topic's row marks that topic read, muted or not, and nothing else")
    func topic() async throws {
        let setup = try await makeSetup()

        await setup.marker.markAllRead(.scope(.subscription(setup.noisy.id)))

        #expect(try await setup.unread(setup.noisy) == 0, "a muted topic is marked from its own row")
        #expect(try await setup.unread(setup.quiet) == 3)
        #expect(try await setup.unread(setup.other) == 1)
        #expect(setup.sidebar.topic(id: setup.noisy.id)?.unreadCount == 0, "the sidebar reloads")
        #expect(setup.sidebar.totalUnread == 4)
        let marker = try await setup.store.lastReadMarker(for: setup.noisy.id)
        #expect(marker?.messageID == "n2", "the last-read marker moves to the topic's newest")
    }

    // MARK: - Server

    @Test("A server's menu marks every topic on it read, muted ones included")
    func server() async throws {
        let setup = try await makeSetup()
        #expect(setup.sidebar.sections.first?.unreadCount == 5, "the server's count includes its muted topic")

        await setup.marker.markAllRead(.server(setup.quiet.serverID))

        #expect(try await setup.unread(setup.quiet) == 0)
        #expect(try await setup.unread(setup.noisy) == 0, "a muted topic is still under its server")
        #expect(try await setup.unread(setup.other) == 1, "another server's topics stay unread")
        #expect(setup.sidebar.totalUnread == 1)
        #expect(setup.sidebar.sections.first?.unreadCount == 0)
        #expect(try await setup.store.lastReadMarker(for: setup.quiet.id)?.messageID == "q3")
        #expect(try await setup.store.lastReadMarker(for: setup.noisy.id)?.messageID == "n2")
    }

    @Test("The store's server mark leaves a message newer than its cutoff unread")
    func serverCutoff() async throws {
        let setup = try await makeSetup()
        let cutoff = TestDate.reference.addingTimeInterval(3 * 60)

        try await setup.store.markAllRead(through: ReadCutoffs(bySubscription: [setup.quiet.id: cutoff, setup.noisy.id: cutoff]))

        #expect(try await setup.isRead(setup.quiet, "q1"))
        #expect(try await setup.isRead(setup.quiet, "q2"))
        #expect(try await setup.isRead(setup.noisy, "n1"))
        #expect(try await !setup.isRead(setup.quiet, "q3"), "newer than the cutoff")
        #expect(try await !setup.isRead(setup.noisy, "n2"), "newer than the cutoff")
        #expect(try await setup.store.lastReadMarker(for: setup.quiet.id)?.messageID == "q2")
    }

    // MARK: - Inboxes

    @Test("Unread marks every topic read, muted ones included, as it lists them")
    func unreadInbox() async throws {
        let setup = try await makeSetup()

        await setup.marker.markAllRead(.scope(.all))

        #expect(try await setup.store.unreadCounts().total == 0)
        #expect(setup.sidebar.totalUnread == 0)
        #expect(setup.sidebar.unreadCount(for: .urgent) == 0)
    }

    @Test("A priority inbox marks what it shows: muted topics only when they're included")
    func priorityInboxMutedRule() async throws {
        let setup = try await makeSetup()
        #expect(setup.sidebar.unreadCount(for: .urgent) == 3, "q1, q3 and o1; n1's topic is muted")

        await setup.marker.markAllRead(.scope(.priority(5)))

        #expect(try await setup.isRead(setup.quiet, "q1"))
        #expect(try await setup.isRead(setup.quiet, "q3"))
        #expect(try await setup.isRead(setup.other, "o1"))
        #expect(try await !setup.isRead(setup.noisy, "n1"), "the inbox leaves muted topics out")
        #expect(try await !setup.isRead(setup.quiet, "q2"), "another priority")
        #expect(setup.sidebar.unreadCount(for: .urgent) == 0)

        setup.settings.priorityInboxesIncludeMuted = true
        await setup.marker.markAllRead(.scope(.priority(5)))
        #expect(try await setup.isRead(setup.noisy, "n1"), "included once the reader asks for muted topics")
        #expect(try await !setup.isRead(setup.noisy, "n2"), "another priority")
    }

    // MARK: - The open list

    @Test("A mark covering the open list drops its sticky message and reloads it")
    func openListCovered() async throws {
        let setup = try await makeSetup()
        setup.list.setScope(.subscription(setup.quiet.id))
        setup.list.setReadFilter(.unread)
        setup.list.open(MessageID(subscriptionID: setup.quiet.id, ntfyID: "q1"))
        await setup.list.load()
        #expect(setup.list.stickyMessageID != nil)

        await setup.marker.markAllRead(.server(setup.quiet.serverID))

        #expect(setup.list.stickyMessageID == nil)
        #expect(setup.list.groups.isEmpty, "the unread list is empty")
        #expect(setup.list.scopeUnreadCount == 0)
    }

    @Test("A mark elsewhere reloads the open list but keeps its sticky message")
    func openListElsewhere() async throws {
        let setup = try await makeSetup()
        setup.list.setScope(.all)
        setup.list.open(MessageID(subscriptionID: setup.quiet.id, ntfyID: "q1"))
        await setup.list.load()
        #expect(setup.list.scopeUnreadCount == 6)

        await setup.marker.markAllRead(.scope(.subscription(setup.other.id)))

        #expect(setup.list.stickyMessageID != nil)
        #expect(setup.list.scopeUnreadCount == 5, "Unread's count follows")
    }

    @Test("Pane 2's mark all reloads the sidebar through the same marker")
    func openListPath() async throws {
        let setup = try await makeSetup()
        setup.list.setScope(.subscription(setup.quiet.id))
        await setup.list.load()

        await setup.marker.markOpenListRead(setup.list)

        #expect(try await setup.unread(setup.quiet) == 0)
        #expect(setup.sidebar.topic(id: setup.quiet.id)?.unreadCount == 0)
        #expect(setup.sidebar.totalUnread == 3)
    }
}
