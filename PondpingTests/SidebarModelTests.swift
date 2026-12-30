//
//  SidebarModelTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Pane 1's grouping, sorting, hiding and empty-state rules (#5).
@Suite("Sidebar model")
struct SidebarModelTests {

    // MARK: - Helpers

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func topic(
        _ title: String,
        unread: Int = 0,
        newest: Date? = nil,
        id: UUID = UUID()
    ) -> SidebarModel.TopicRow {
        SidebarModel.TopicRow(
            id: id,
            title: title,
            topic: title.lowercased(),
            isMuted: false,
            unreadCount: unread,
            newestMessageTime: newest
        )
    }

    private func section(_ topics: [SidebarModel.TopicRow], host: String = "ntfy.example.com") -> SidebarModel.ServerSection {
        SidebarModel.ServerSection(id: UUID(), host: host, lacksInstantPush: false, topics: topics)
    }

    // MARK: - Sorting

    @Test("Recent activity puts the newest message first, and never-messaged topics last")
    func recentActivitySort() {
        let topics = [
            topic("Quiet"),
            topic("Old", newest: Self.t0),
            topic("New", newest: Self.t0.addingTimeInterval(60)),
        ]
        let sorted = SidebarModel.sorted(topics, by: .recentActivity)
        #expect(sorted.map(\.title) == ["New", "Old", "Quiet"])
    }

    @Test("Name sort is case- and number-aware")
    func nameSort() {
        let topics = [topic("backups"), topic("Alerts"), topic("host10"), topic("host2")]
        let sorted = SidebarModel.sorted(topics, by: .name)
        #expect(sorted.map(\.title) == ["Alerts", "backups", "host2", "host10"])
    }

    /// Two topics with no messages tie on activity. Without a tiebreak they
    /// could swap places from one draw to the next.
    @Test("Ties break on the title, so the order is stable")
    func tiesAreStable() {
        let topics = [topic("Zulu"), topic("Alpha"), topic("Mike")]
        #expect(SidebarModel.sorted(topics, by: .recentActivity).map(\.title) == ["Alpha", "Mike", "Zulu"])
        #expect(SidebarModel.sorted(topics.reversed(), by: .recentActivity).map(\.title) == ["Alpha", "Mike", "Zulu"])
    }

    // MARK: - Hiding read topics

    @Test("Hiding read topics keeps only those with something unread")
    func hidingRead() {
        let sections = [section([topic("A", unread: 3), topic("B")])]
        let visible = SidebarModel.visible(sections: sections, sort: .name, hidingRead: true, pinning: nil)
        #expect(visible.flatMap(\.topics).map(\.title) == ["A"])

        let all = SidebarModel.visible(sections: sections, sort: .name, hidingRead: false, pinning: nil)
        #expect(all.flatMap(\.topics).map(\.title) == ["A", "B"])
    }

    /// Reading the last message in the selected topic must not pull its row
    /// out from under Pane 2.
    @Test("The selected topic stays visible with nothing unread")
    func selectionIsPinned() {
        let selected = topic("B")
        let sections = [section([topic("A", unread: 3), selected])]
        let visible = SidebarModel.visible(
            sections: sections, sort: .name, hidingRead: true, pinning: .subscription(selected.id)
        )
        #expect(visible.flatMap(\.topics).map(\.title) == ["A", "B"])
    }

    @Test("A server with every topic hidden loses its header too")
    func emptySectionsAreDropped() {
        let sections = [section([topic("A", unread: 1)], host: "one"), section([topic("B")], host: "two")]
        let visible = SidebarModel.visible(sections: sections, sort: .name, hidingRead: true, pinning: nil)
        #expect(visible.map(\.host) == ["one"])
    }

    // MARK: - Empty states

    @Test("Each way of being empty has its own state")
    func emptyStates() {
        #expect(SidebarModel.emptyState(serverCount: 0, subscriptionCount: 0, visibleTopicCount: 0) == .noServers)
        #expect(SidebarModel.emptyState(serverCount: 1, subscriptionCount: 0, visibleTopicCount: 0) == .noSubscriptions)
        #expect(SidebarModel.emptyState(serverCount: 1, subscriptionCount: 2, visibleTopicCount: 0) == .nothingUnread)
        #expect(SidebarModel.emptyState(serverCount: 1, subscriptionCount: 2, visibleTopicCount: 1) == nil)
    }

    @Test("Monograms come from the first letter or digit, uppercased")
    func monograms() {
        #expect(topic("backups").monogram == "B")
        #expect(topic("_42-alerts").monogram == "4")
        #expect(topic("---").monogram == "#")
    }

    /// A flagged topic's row is only a triangle, so without this an iPhone
    /// never said what to do about the terms.
    @Test("Terms not accepted is explained under the server's name; one refused topic isn't (#145)")
    func notedProblem() {
        func noted(_ state: SyncEngine.ServerState, _ topics: [SyncProblem]) -> SyncProblem? {
            SubscriptionSidebarView.notedProblem(state: state, topicProblems: topics)
        }
        #expect(noted(.idle, [.termsNotAccepted, .termsNotAccepted]) == .termsNotAccepted)
        #expect(noted(.live, [.forbidden, .termsNotAccepted]) == .termsNotAccepted)
        #expect(noted(.live, [.forbidden]) == nil)
        #expect(noted(.failed(.unauthorized), [.termsNotAccepted]) == .unauthorized, "the server's own problem comes first")
    }

    @Test("Accessibility labels speak the count and muting, and skip zero")
    func accessibilityLabels() {
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Backups", count: 18, isMuted: false) == "Backups, 18 unread")
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "CI", count: 0, isMuted: true) == "CI, muted")
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Quiet", count: 0, isMuted: false) == "Quiet")
    }

    @Test("A topic's own retention is spoken after muting and before a problem and the count (#64)")
    func accessibilityLabelsWithRetention() {
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Backups", count: 18, isMuted: false, retention: nil) == "Backups, 18 unread")
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Backups", count: 18, isMuted: false, retention: .oneWeek) == "Backups, deletes after 1 week, 18 unread")
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "Backups", count: 18, isMuted: true, retention: .oneWeek) == "Backups, muted, deletes after 1 week, 18 unread")
        #expect(SubscriptionSidebarView.accessibilityLabel(title: "CI", count: 0, isMuted: true, retention: .never) == "CI, muted, never deletes")
        #expect(
            SubscriptionSidebarView.accessibilityLabel(title: "CI", count: 2, isMuted: true, retention: .threeMonths, problem: .forbidden)
                == "CI, muted, deletes after 3 months, \(SyncProblem.forbidden.title), 2 unread"
        )
        #expect(
            SubscriptionSidebarView.accessibilityLabel(title: "CI", count: 0, isMuted: false, retention: nil, problem: .forbidden)
                == "CI, \(SyncProblem.forbidden.title)"
        )
    }

    @Test("The mute item is named for what it does, and VoiceOver hears the state (#40)")
    func muteItem() {
        #expect(SubscriptionSidebarView.muteTitle(isMuted: false) == "Mute")
        #expect(SubscriptionSidebarView.muteTitle(isMuted: true) == "Unmute")
        #expect(SubscriptionSidebarView.muteAccessibilityLabel(isMuted: false) == "Mute, topic is not muted")
        #expect(SubscriptionSidebarView.muteAccessibilityLabel(isMuted: true) == "Unmute, topic is muted")
    }

    // MARK: - Against the store

    @Test("Loading the fixture groups topics by server with the store's counts")
    @MainActor
    func loadsTheFixture() async throws {
        let store = try makeTestStore()
        await UITestFixture.seed(into: store)
        let model = SidebarModel(subscriptions: store, messages: store)

        #expect(model.emptyState(visibleTopicCount: 0) == nil, "nothing is empty before the first load")
        await model.load()

        #expect(model.loadFailure == nil)
        #expect(model.serverCount == UITestFixture.serverCount)
        #expect(model.subscriptionCount == UITestFixture.topics.count)
        #expect(model.totalUnread == UITestFixture.unreadCount)
        #expect(model.sections.map(\.host) == ["ntfy.pond.example:8443", "ntfy.sh"])
        #expect(model.sections.flatMap(\.topics).map(\.unreadCount).reduce(0, +) == UITestFixture.unreadCount)

        let backups = try #require(model.sections.flatMap(\.topics).first { $0.topic == "backups-7Qx2" })
        #expect(backups.title == "Backups")
        #expect(backups.unreadCount == 18)
        #expect(backups.newestMessageTime != nil)
        #expect(model.contains(.subscription(backups.id)))
        #expect(!model.contains(.subscription(UUID())))
        #expect(model.contains(.all))

        let quiet = try #require(model.sections.flatMap(\.topics).first { $0.topic == "quiet-topic" })
        #expect(quiet.newestMessageTime == nil)
        let ntfySH = model.visibleSections(sort: .recentActivity, hidingRead: false, pinning: nil)[1]
        #expect(ntfySH.topics.last?.topic == "quiet-topic")
    }

    @Test("An empty store is the no-servers state")
    @MainActor
    func emptyStoreHasNoServers() async throws {
        let store = try makeTestStore()
        let model = SidebarModel(subscriptions: store, messages: store)
        await model.load()
        #expect(model.emptyState(visibleTopicCount: 0) == .noServers)
    }
}
