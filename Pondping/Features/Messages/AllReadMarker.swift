//
//  AllReadMarker.swift
//  Pondping
//

import Foundation

/// What a sidebar Mark All as Read covers (#62).
nonisolated enum MarkAllReadTarget: Sendable, Hashable {
    /// A topic, Unread or a priority inbox: the scope the row opens.
    case scope(MessageScope)
    /// Every topic on a server.
    case server(UUID)
}

/// Every Mark All as Read goes through here: Pane 2's bar and ⌘K, and the
/// sidebar's topic, server and inbox menus (#62), and the Home Screen icon's
/// menu (#94). Owning the "after" in one
/// place keeps the entry points from drifting apart: the open list
/// reloads (and, when it shows what was marked, drops its sticky message and
/// divider), then the sidebar reloads.
///
/// The badge, the delivered notifications, the menu bar extra and read sync
/// all follow from the sidebar's reload: `RootView` watches
/// `SidebarModel.totalUnread`, and a mark that changed anything changes it.
@MainActor
final class AllReadMarker {

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    private let settings: AppSettings?
    private let sidebar: SidebarModel
    private let messageList: MessageListModel

    init(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        settings: AppSettings?,
        sidebar: SidebarModel,
        messageList: MessageListModel
    ) {
        self.subscriptions = subscriptions
        self.messages = messages
        self.settings = settings
        self.sidebar = sidebar
        self.messageList = messageList
    }

    /// Pane 2's own, after its confirmation. The cutoff is the newest message
    /// the list had loaded when the confirmation opened, which is what the
    /// reader was looking at (#127).
    func markOpenListRead(_ choice: MessageListModel.MarkAllChoice) async {
        await messageList.markAllRead(choice)
        await sidebar.load()
    }

    /// The sidebar's, with no confirmation: it's only reached through a
    /// deliberate touch-and-hold or right-click (#62).
    ///
    /// No list is open on the scope, so the cutoffs are each topic's newest
    /// message in the store *now*. A message that lands after this read
    /// stays unread, as with the bar's. Per topic, so one server's future
    /// `time` can't mark another server's messages (#83).
    func markAllRead(_ target: MarkAllReadTarget) async {
        let coversOpenList: Bool
        do {
            switch target {
            case .scope(let scope):
                // What the inbox shows: a priority inbox leaves muted topics
                // out unless the reader asked for them, as its list does. A
                // topic's own row marks it whether or not it's muted.
                let includingMuted = MessageListModel.includesMutedTopics(in: scope, settings: settings)
                let cutoffs = try await messages.readCutoffs(in: scope, includingMuted: includingMuted)
                guard !cutoffs.isEmpty else { return }
                try await messages.markAllRead(through: cutoffs)
                coversOpenList = messageList.scope == scope

            case .server(let serverID):
                // Muted topics included: they're still listed under their
                // server, so "this server" means every topic the reader sees
                // under its header.
                let ids = Set(try await subscriptions.subscriptions().filter { $0.serverID == serverID }.map(\.id))
                var cutoffs = ReadCutoffs()
                for id in ids {
                    let topic = try await messages.readCutoffs(in: .subscription(id), includingMuted: true)
                    cutoffs.bySubscription.merge(topic.bySubscription) { $1 }
                }
                guard !cutoffs.isEmpty else { return }
                try await messages.markAllRead(through: cutoffs)
                coversOpenList = if case .subscription(let open) = messageList.scope { ids.contains(open) } else { false }
            }
        } catch {
            // As the sidebar's other menu actions: nothing was marked, and
            // the counts still say so.
            return
        }
        await messageList.didMarkAllRead(coveringScope: coversOpenList)
        await sidebar.load()
    }
}
