//
//  MessageListModel.swift
//  Pondping
//

import Foundation

/// One date-headed run of rows in Pane 2. Adapted from Pondscroll's
/// `ArticleGroup` (#7).
nonisolated struct MessageGroup: Identifiable, Hashable, Sendable {
    /// Start of the group's day, in the calendar that built it.
    let day: Date
    /// `TODAY`, `YESTERDAY`, or `MONDAY, JULY 13, 2026`.
    let title: String
    let rows: [MessageRow]

    var id: Date { day }
}

/// Splits a newest-first list into days. Copied from Pondscroll's
/// `ArticleGrouping`, on the server's `time`, which is the only date an ntfy
/// message has.
nonisolated enum MessageGrouping {

    static func groups(for rows: [MessageRow], now: Date, calendar: Calendar = .current) -> [MessageGroup] {
        var groups: [MessageGroup] = []
        var currentDay: Date?
        var bucket: [MessageRow] = []
        // One formatter for the list, built only if a header needs it.
        // Pondscroll measured ~130 ms for a formatter per header on an iPad.
        var formatter: DateFormatter?

        func flush() {
            guard let day = currentDay, !bucket.isEmpty else { return }
            groups.append(MessageGroup(
                day: day,
                title: title(for: day, now: now, calendar: calendar, formatter: &formatter),
                rows: bucket
            ))
            bucket.removeAll()
        }

        for row in rows {
            let day = calendar.startOfDay(for: row.time)
            if day != currentDay {
                flush()
                currentDay = day
            }
            bucket.append(row)
        }
        flush()
        return groups
    }

    static func title(for day: Date, now: Date, calendar: Calendar = .current) -> String {
        var formatter: DateFormatter?
        return title(for: day, now: now, calendar: calendar, formatter: &formatter)
    }

    private static func title(
        for day: Date,
        now: Date,
        calendar: Calendar,
        formatter: inout DateFormatter?
    ) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "TODAY" }
        let today = calendar.startOfDay(for: now)
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "YESTERDAY"
        }
        let reusable = formatter ?? {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.locale = calendar.locale ?? .current
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMdyyyy")
            return formatter
        }()
        formatter = reusable
        return reusable.string(from: day).localizedUppercase
    }
}

/// What Pane 2 draws, and the only place its read-state changes are made.
/// Adapted from Pondscroll's `ArticleListModel` (#7).
///
/// **No `@Query`**, as in the sidebar: everything goes through `MessageStore`.
/// Reloads are explicit: after a scope, filter or search change, after a
/// read-state change, after every sync write (`AppEnvironment` wires that
/// up), and on returning to the foreground.
@MainActor
@Observable
final class MessageListModel {

    /// Rows fetched at once. Applied after search, so a late match isn't cut.
    nonisolated static let fetchLimit = 500
    /// Pondscroll #91: a search per keystroke queued a full scan per
    /// character on the store actor.
    nonisolated static let searchDebounce: Duration = .milliseconds(250)

    private let messages: any MessageStore
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let searchDelay: Duration
    private let session: ReadingSessionStore?

    // MARK: Inputs

    private(set) var scope: MessageScope = .all
    /// Seeded from the stored session, so the list comes back the way it was
    /// left. The view goes through `setReadFilter(_:)`, which persists it.
    var readFilter: ReadFilter = .unread
    var searchText = ""

    // MARK: Outputs

    private(set) var groups: [MessageGroup] = []
    private(set) var matchCount = 0
    /// Unread in the scope, whatever the search and filter. It's what
    /// mark-all-read acts on, so the header and that button read it.
    private(set) var scopeUnreadCount = 0
    private(set) var failure: String?
    private(set) var hasLoaded = false
    /// Bumped by every load that finishes. The detail view watches it to
    /// notice a sync deleting the message it shows (#6).
    private(set) var revision = 0

    /// The message last opened. Layered over the query, never written to the
    /// store, so a message marked read on open stays listed (and highlighted)
    /// under the Unread filter until another message or scope is chosen.
    /// Pondscroll's `stickyArticleID`.
    private(set) var stickyMessageID: MessageID?

    /// Newest message in the scope when the list last loaded. Mark-all-read's
    /// cutoff, never `.now`, so a message arriving between the draw and the
    /// tap isn't marked read unseen (#4).
    private var scopeNewestTime: Date?
    private var loadToken = 0
    private(set) var pendingSearch: Task<Void, Never>?

    init(
        messages: any MessageStore,
        session: ReadingSessionStore? = nil,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { .now },
        searchDelay: Duration = MessageListModel.searchDebounce
    ) {
        self.messages = messages
        self.session = session
        self.calendar = calendar
        self.now = now
        self.searchDelay = searchDelay
        // Read here rather than restored by `RootView`, because Pane 2's first
        // load starts from its own `.task(id: scope)` and can win that race
        // (Pondscroll).
        if let stored = session?.load().readFilter {
            readFilter = stored
        }
    }

    var query: MessageQuery {
        MessageQuery(
            scope: scope,
            unreadOnly: readFilter == .unread,
            searchText: searchText,
            limit: Self.fetchLimit
        )
    }

    // MARK: - Selection

    /// Returns whether the scope moved, which is what tells the view a reload
    /// is owed. Clears the sticky message, which belongs to the old scope.
    @discardableResult
    func setScope(_ newScope: MessageScope) -> Bool {
        guard newScope != scope else { return false }
        scope = newScope
        stickyMessageID = nil
        return true
    }

    func open(_ id: MessageID) {
        stickyMessageID = id
    }

    func setReadFilter(_ filter: ReadFilter) {
        guard filter != readFilter else { return }
        readFilter = filter
        session?.setReadFilter(filter)
    }

    // MARK: - Loading

    /// Reloads after the typing stops. An empty search loads at once, so
    /// clearing the field snaps the list back.
    func searchTextChanged() {
        pendingSearch?.cancel()
        let delay = query.normalizedSearchText == nil ? nil : searchDelay
        pendingSearch = Task { [weak self] in
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            await self?.load()
        }
    }

    func load() async {
        loadToken += 1
        let token = loadToken
        let query = self.query

        do {
            var results = try await messages.messages(matching: query)
            let counts = try await messages.unreadCounts()
            let newest = try await messages.messages(matching: MessageQuery(scope: query.scope, limit: 1)).first?.time

            if let sticky = try await stickyMessage(missingFrom: results, query: query) {
                results = Self.splice(sticky, into: results)
            }

            // A newer load started while this one was in the store.
            guard token == loadToken else { return }

            let rows = results.map { MessageRow($0) }
            matchCount = rows.count
            scopeUnreadCount = switch query.scope {
            case .all: counts.total
            case .subscription(let id): counts.count(for: id)
            }
            scopeNewestTime = newest
            groups = MessageGrouping.groups(for: rows, now: now(), calendar: calendar)
            failure = nil
        } catch {
            guard token == loadToken else { return }
            failure = error.localizedDescription
        }
        hasLoaded = true
        revision += 1
    }

    /// The opened message, when the Unread filter has just dropped it. Nil
    /// while searching: splicing a non-match into a search reads as a bug.
    private func stickyMessage(missingFrom results: [MessageSnapshot], query: MessageQuery) async throws -> MessageSnapshot? {
        guard let stickyMessageID,
              query.unreadOnly,
              query.normalizedSearchText == nil,
              !results.contains(where: { $0.id == stickyMessageID })
        else { return nil }
        guard let message = try await messages.message(id: stickyMessageID) else { return nil }
        if case .subscription(let id) = query.scope, message.subscriptionID != id { return nil }
        return message
    }

    /// Back where the reader last saw it, so the row doesn't jump on return.
    nonisolated static func splice(_ message: MessageSnapshot, into results: [MessageSnapshot]) -> [MessageSnapshot] {
        var results = results
        let index = results.firstIndex { $0.time < message.time } ?? results.count
        results.insert(message, at: index)
        return results
    }

    // MARK: - Read state

    func toggleRead(_ message: MessageSnapshot) async {
        do {
            try await messages.setRead(message.id, !message.isRead)
        } catch {
            failure = error.localizedDescription
            return
        }
        await load()
    }

    /// Marks the scope read up to the newest message the list had loaded.
    /// The scope, not the query: the search field doesn't narrow it, and the
    /// confirmation says so.
    ///
    /// Clears the sticky message. It's there as a chance to mark one message
    /// unread again, and "mark everything read" is the reader saying they're
    /// done with the list, which should then be empty under Unread.
    func markAllRead() async {
        guard let cutoff = scopeNewestTime else { return }
        stickyMessageID = nil
        do {
            try await messages.markAllRead(in: scope, through: cutoff)
        } catch {
            failure = error.localizedDescription
            return
        }
        await load()
    }
}
