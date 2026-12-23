//
//  MenuBarModel.swift
//  Pondping
//

import Foundation

/// What the Mac's menu bar extra shows (#21): the unread count and the newest
/// unread messages.
///
/// Its own small model rather than a second view of `MessageListModel`. That
/// one is Pane 2's, with its scope, search and filter, and a menu reading it
/// would show whatever topic the window last had open, or move it. #16 kept
/// the Mac to one window for the same reason.
///
/// **Muted topics are left out**, of the count and of the list, the same as
/// the Dock badge (ntfy-ios PR 24). The menu bar is a glance at what wants
/// reading, and a muted topic asked not to want anything.
@MainActor
@Observable
final class MenuBarModel {

    nonisolated struct Item: Identifiable, Hashable, Sendable {
        let id: MessageID
        let headline: String
        let topic: String
        let time: Date
    }

    /// Enough to see what's new without the menu running off the screen.
    nonisolated static let itemLimit = 10
    /// A menu item is as wide as its longest title, so a long headline
    /// would make the whole menu that wide.
    nonisolated static let headlineLength = 60

    private(set) var unreadCount = 0
    private(set) var items: [Item] = []

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    /// The rows behind `items`, so a reload parses only what's new.
    private var rowCache: [MessageID: MessageRow] = [:]
    private var loadToken = 0

    init(subscriptions: any SubscriptionStore, messages: any MessageStore) {
        self.subscriptions = subscriptions
        self.messages = messages
    }

    /// Reads the count and the newest unread messages again. A failed read
    /// keeps what's shown, rather than blanking the menu bar.
    ///
    /// **The rows are built off the main actor (#120, F-1263c9d22d)**, through
    /// the message list's `MessageRow.rows`. A headline can be a parse, this
    /// runs at every reload of the panes, and a publisher sets how often that
    /// is.
    func load() async {
        loadToken += 1
        let token = loadToken
        do {
            let subscriptionSnapshots = try await subscriptions.subscriptions()
            let counts = try await messages.unreadCounts()
            let muted = Set(subscriptionSnapshots.filter(\.isMuted).map(\.id))
            let names = Dictionary(
                subscriptionSnapshots.map { ($0.id, $0.displayName) },
                uniquingKeysWith: { first, _ in first }
            )

            // One query when nothing is muted. Otherwise one per unmuted
            // topic with something unread, because the newest ten across
            // every topic could all be a muted one's, which would leave the
            // menu short.
            var newest: [MessageSnapshot]
            if muted.isEmpty {
                newest = try await messages.messages(matching: MessageQuery(unreadOnly: true, limit: Self.itemLimit))
            } else {
                newest = []
                for (id, count) in counts.bySubscription where count > 0 && !muted.contains(id) {
                    newest += try await messages.messages(
                        matching: MessageQuery(scope: .subscription(id), unreadOnly: true, limit: Self.itemLimit)
                    )
                }
                newest.sort { $0.time > $1.time }
            }

            let shown = Array(newest.prefix(Self.itemLimit))
            let rows = await MessageRow.rows(for: shown, reusing: rowCache)
            rowCache = rows
            // A newer load started meanwhile, and what it read is newer.
            guard token == loadToken else { return }
            unreadCount = counts.badgeCount(mutedSubscriptionIDs: muted)
            items = shown.compactMap { message in
                guard let row = rows[message.id] else { return nil }
                return Item(
                    id: message.id,
                    headline: Self.shortened(row.headline),
                    topic: names[message.subscriptionID] ?? "",
                    time: message.time
                )
            }
        } catch {
            return
        }
    }

    /// Cut at a word near `headlineLength`, with an ellipsis.
    nonisolated static func shortened(_ text: String, to length: Int = headlineLength) -> String {
        guard text.count > length else { return text }
        let cut = text.prefix(length)
        var atWord = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        // Separators only, so "finished," loses its comma but "(Front)"
        // keeps its bracket.
        while let last = atWord.last, last.isWhitespace || ",.;:-–—".contains(last) {
            atWord.removeLast()
        }
        return atWord + "…"
    }
}
