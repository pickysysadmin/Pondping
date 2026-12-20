//
//  SidebarModel.swift
//  Pondping
//

import Foundation

/// How Pane 1 orders the topics under each server (ntfy-ios PR 60, #5).
nonisolated enum SidebarSort: String, CaseIterable, Identifiable, Sendable {
    /// Newest message first. The default, because a feed reader's first
    /// question is "what's new?".
    case recentActivity
    case name

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recentActivity: "Recent Activity"
        case .name: "Name"
        }
    }
}

/// What Pane 1 draws when it has no topics to draw.
///
/// Three different situations that each need a different word. A header over
/// blank space reads as a load that failed rather than a feed that's caught up.
nonisolated enum SidebarEmptyState: Equatable, Sendable {
    /// A fresh install.
    case noServers
    /// Servers, but no topics on any of them.
    case noSubscriptions
    /// "Hide read topics" is on and has hidden every one.
    case nothingUnread
}

/// The tree Pane 1 draws, assembled from the store protocols (#5). Adapted
/// from Pondscroll's `SidebarModel`.
///
/// **No `@Query`.** Everything goes through `SubscriptionStore` and
/// `MessageStore`, so this file doesn't import SwiftData and views never see a
/// `ModelContext`. The cost is that reloads are explicit: `load()` runs at
/// launch, sync calls it after every write (#6), and #7 after a read-state
/// change.
///
/// **Sorting and hiding happen at draw time, not in `load()`.** Flipping either
/// option then costs no store round trip, and every count on screen still comes
/// from the one `unreadCounts()` call.
@MainActor
@Observable
final class SidebarModel {

    /// One subscription row, with its unread count resolved.
    nonisolated struct TopicRow: Identifiable, Hashable, Sendable {
        let id: UUID
        /// The rename if there is one, otherwise the topic (ntfy-ios PR 50).
        let title: String
        let topic: String
        let isMuted: Bool
        let unreadCount: Int
        let newestMessageTime: Date?
        /// The topic's own retention, or nil for the app-wide setting (#11).
        var retentionOverride: MessageRetention? = nil

        /// The letter on the topic's tile. There's no per-topic icon or emoji
        /// in ntfy to draw instead, and #6 chose not to add one locally.
        var monogram: String {
            title.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "#"
        }
    }

    /// One server and the topics subscribed on it.
    ///
    /// Pondping can talk to several servers, so each gets a section headed by
    /// its host, where Pondscroll's single FreshRSS host heads the whole
    /// sidebar.
    nonisolated struct ServerSection: Identifiable, Hashable, Sendable {
        let id: UUID
        let host: String
        /// ntfy.sh, or a server not pointed at the relay (#6, #20). Its
        /// section says so, because otherwise the reader waits for pushes
        /// that will never come.
        let lacksInstantPush: Bool
        /// Added with a sign-in, so it has an ntfy account whose saved
        /// topics can be imported (#79).
        var signsIn = false
        let topics: [TopicRow]

        /// Muted topics included, like the server's Mark All as Read (#62),
        /// which is disabled when this is zero.
        var unreadCount: Int {
            topics.reduce(0) { $0 + $1.unreadCount }
        }
    }

    private(set) var sections: [ServerSection] = []
    private(set) var totalUnread = 0
    private(set) var serverCount = 0
    private(set) var subscriptionCount = 0
    private(set) var loadFailure: String?
    private(set) var hasLoaded = false

    /// Unread in each enabled priority inbox (#41). An inbox with nothing
    /// unread is absent rather than zero, as in `UnreadCounts`.
    private(set) var priorityUnread: [PriorityInbox: Int] = [:]

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    /// Which priority inboxes to count, and whether muted topics count in
    /// them (#41). Nil in tests that don't care, which means none.
    private let settings: AppSettings?

    init(subscriptions: any SubscriptionStore, messages: any MessageStore, settings: AppSettings? = nil) {
        self.subscriptions = subscriptions
        self.messages = messages
        self.settings = settings
    }

    func unreadCount(for inbox: PriorityInbox) -> Int {
        priorityUnread[inbox] ?? 0
    }

    /// Rebuilds the tree from the store. Every count comes from one
    /// `unreadCounts()` call, so the total and the rows can't disagree.
    func load() async {
        do {
            let servers = try await subscriptions.servers()
            let subscriptionSnapshots = try await subscriptions.subscriptions()
            let counts = try await messages.unreadCounts()
            // One count per enabled inbox, and none at all with every toggle
            // off, so the feature costs nothing until it's used.
            let includingMuted = settings?.priorityInboxesIncludeMuted ?? false
            var priorityUnread: [PriorityInbox: Int] = [:]
            for inbox in settings?.enabledPriorityInboxes ?? [] {
                let count = try await messages.unreadCount(priority: inbox.rawValue, includingMuted: includingMuted)
                if count > 0 { priorityUnread[inbox] = count }
            }

            sections = Self.build(servers: servers, subscriptions: subscriptionSnapshots, counts: counts)
            topicsByID = Dictionary(
                sections.flatMap(\.topics).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let serverByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            serversBySubscription = Dictionary(
                subscriptionSnapshots.compactMap { subscription in
                    serverByID[subscription.serverID].map { (subscription.id, $0) }
                },
                uniquingKeysWith: { first, _ in first }
            )
            totalUnread = counts.total
            self.priorityUnread = priorityUnread
            serverCount = servers.count
            subscriptionCount = subscriptionSnapshots.count
            loadFailure = nil
        } catch {
            loadFailure = error.localizedDescription
        }
        hasLoaded = true
    }

    /// The row for a subscription, for Pane 2's title and each message row's
    /// topic in the Unread view (#7).
    func topic(id: UUID) -> TopicRow? {
        topicsByID[id]
    }

    /// Built in `load()` alongside `sections`, because Pane 2 looks a topic up
    /// for every row it draws.
    private(set) var topicsByID: [UUID: TopicRow] = [:]

    /// The server a subscription is on, for the attachment view to tell the
    /// reader's own server from an external host (#10).
    func server(forSubscription id: UUID) -> ServerSnapshot? {
        serversBySubscription[id]
    }

    private(set) var serversBySubscription: [UUID: ServerSnapshot] = [:]

    /// Whether a restored scope still names something. A subscription can be
    /// deleted between launches (#6), and a priority inbox turned off (#41).
    /// Restoring onto either would select a row that isn't there.
    func contains(_ scope: MessageScope) -> Bool {
        switch scope {
        case .all: true
        case .subscription(let id): topic(id: id) != nil
        case .priority(let priority):
            PriorityInbox(rawValue: priority).map { settings?.isPriorityInboxEnabled($0) ?? false } ?? false
        }
    }

    func visibleSections(
        sort: SidebarSort,
        hidingRead: Bool,
        pinning selection: MessageScope?
    ) -> [ServerSection] {
        Self.visible(sections: sections, sort: sort, hidingRead: hidingRead, pinning: selection)
    }

    /// Nil while there's anything to draw, and before the first load, so a
    /// launch doesn't flash "No servers" on its way to the real list.
    func emptyState(visibleTopicCount: Int) -> SidebarEmptyState? {
        guard hasLoaded else { return nil }
        return Self.emptyState(
            serverCount: serverCount,
            subscriptionCount: subscriptionCount,
            visibleTopicCount: visibleTopicCount
        )
    }

    // MARK: - Pure rules

    /// Groups subscriptions under their servers, in the store's server order.
    /// A server with no topics keeps its section, so it's still visible as
    /// added. A subscription whose server row is missing is dropped rather
    /// than shown under an invented one, because deletes cascade by hand (#4).
    nonisolated static func build(
        servers: [ServerSnapshot],
        subscriptions: [SubscriptionSnapshot],
        counts: UnreadCounts
    ) -> [ServerSection] {
        var byServer: [UUID: [TopicRow]] = [:]
        for subscription in subscriptions {
            byServer[subscription.serverID, default: []].append(
                TopicRow(
                    id: subscription.id,
                    title: subscription.displayName,
                    topic: subscription.topic,
                    isMuted: subscription.isMuted,
                    unreadCount: counts.count(for: subscription.id),
                    newestMessageTime: subscription.newestMessageTime,
                    retentionOverride: subscription.retentionOverride
                )
            )
        }
        return servers.map { server in
            ServerSection(
                id: server.id,
                host: (try? NtfyServerURL(server.baseURL))?.displayName ?? server.baseURL,
                lacksInstantPush: !server.usesRelay || server.ntfyServer?.isNtfySH == true,
                signsIn: server.authKind != .none,
                topics: byServer[server.id] ?? []
            )
        }
    }

    /// Sorts each section's topics, and with `hidingRead` drops the ones with
    /// nothing unread.
    ///
    /// **The selected topic is kept whatever its count**, as in Pondscroll.
    /// Reading its last message would otherwise pull the row out from under
    /// Pane 2, which is still showing it, and take the way back with it.
    /// A section left with no topics is dropped while hiding, because a bare
    /// host header over nothing is noise.
    nonisolated static func visible(
        sections: [ServerSection],
        sort: SidebarSort,
        hidingRead: Bool,
        pinning selection: MessageScope?
    ) -> [ServerSection] {
        sections.compactMap { section in
            var topics = section.topics
            if hidingRead {
                topics = topics.filter { $0.unreadCount > 0 || selection == .subscription($0.id) }
                guard !topics.isEmpty else { return nil }
            }
            return ServerSection(
                id: section.id,
                host: section.host,
                lacksInstantPush: section.lacksInstantPush,
                signsIn: section.signsIn,
                topics: sorted(topics, by: sort)
            )
        }
    }

    /// Ties break on the title and then the id, so two topics with no messages
    /// (or the same name) can't swap places between draws.
    nonisolated static func sorted(_ topics: [TopicRow], by sort: SidebarSort) -> [TopicRow] {
        topics.sorted { a, b in
            if sort == .recentActivity, a.newestMessageTime != b.newestMessageTime {
                // A topic that has never had a message sorts last.
                return (a.newestMessageTime ?? .distantPast) > (b.newestMessageTime ?? .distantPast)
            }
            let byTitle = a.title.localizedStandardCompare(b.title)
            if byTitle != .orderedSame { return byTitle == .orderedAscending }
            return a.id.uuidString < b.id.uuidString
        }
    }

    nonisolated static func emptyState(
        serverCount: Int,
        subscriptionCount: Int,
        visibleTopicCount: Int
    ) -> SidebarEmptyState? {
        if serverCount == 0 { return .noServers }
        if subscriptionCount == 0 { return .noSubscriptions }
        if visibleTopicCount == 0 { return .nothingUnread }
        return nil
    }
}
