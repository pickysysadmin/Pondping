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

    /// The rows above and below the last-read divider, as drawn (#132).
    struct Runs: Equatable {
        let above: ArraySlice<MessageRow>
        let below: ArraySlice<MessageRow>
        let hasDivider: Bool
    }

    /// Splits the rows where the divider goes: under the divider's row when
    /// reading down in time, above it when the new ones are below.
    ///
    /// **Without the divider, the rows stay in the run they'll be in once it
    /// shows.** Older pages load at one end, and the page with the marker
    /// brings the divider. The rows already on screen would otherwise move
    /// to the other run, which a `List` draws as a delete and an insert.
    func runs(aroundDividerAt divider: MessageID?, order: MessageOrder) -> Runs {
        let index = divider.flatMap { divider in rows.firstIndex { $0.id == divider } }
        let split = switch order {
        case .newestFirst: index.map { $0 + 1 } ?? rows.endIndex
        case .oldestFirst: index ?? rows.startIndex
        }
        return Runs(above: rows[..<split], below: rows[split...], hasDivider: index != nil)
    }
}

/// Splits a list into days, in whichever order it's in (#8). Copied from
/// Pondscroll's `ArticleGrouping`, on the server's `time`, which is the only
/// date an ntfy message has.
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

/// Where Pane 2 scrolls after a load that owes a landing (#8).
nonisolated enum MessageScrollTarget: Hashable, Sendable {
    /// The "New since you last read" divider.
    case divider
    /// A message a deep link (#13) or restore asked for.
    case message(MessageID)
    case top
    /// The newest message, in oldest-first order with nothing new.
    case bottom
    /// Keeps a row where it was, at the top of the screen, after a page of
    /// older messages went in above it (oldest-first, #23). Not a landing.
    case keep(MessageID)
}

/// A landing for the view to perform once. The token makes two requests for
/// the same target distinct, so `onChange` fires for both.
nonisolated struct MessageScrollRequest: Hashable, Sendable {
    let target: MessageScrollTarget
    let token: Int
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

    /// Rows in a page. Applied after search, so a late match isn't cut.
    /// A load fetches the pages the reader has scrolled to, no more (#23).
    nonisolated static let fetchLimit = 500
    /// How close to the older end of the list a row on screen has to be to
    /// fetch the next page, so it's usually in before the reader gets there.
    nonisolated static let olderPageMargin = 50
    /// Pondscroll #91: a search per keystroke queued a full scan per
    /// character on the store actor.
    nonisolated static let searchDebounce: Duration = .milliseconds(250)

    private let messages: any MessageStore
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let searchDelay: Duration
    private let session: ReadingSessionStore?
    private let settings: AppSettings?

    /// What one Mark All as Read would mark: what a load read, together with
    /// what it was read for (#127, F-e080133a7b). The cutoffs used to be kept
    /// on their own, so a scope whose list hadn't loaded yet (or failed to,
    /// or was cancelled) was confirmed by name and the previous scope's
    /// messages were marked.
    nonisolated struct MarkAllChoice: Hashable, Sendable {
        let scope: MessageScope
        let includesMutedTopics: Bool
        /// Each topic's newest message in the scope when the list loaded.
        /// Never `.now`, so a message arriving between the draw and the tap
        /// isn't marked read unseen (#4). Per topic, so one server's future
        /// `time` can't carry the cutoff past another server's unseen
        /// messages (#83).
        let cutoffs: ReadCutoffs
        let unreadCount: Int
    }

    /// Nil unless the last load read the scope that's selected now. The view
    /// takes it as the confirmation opens, and hands the same one back.
    var markAllChoice: MarkAllChoice? {
        guard let lastRead, isCurrent(lastRead) else { return nil }
        return lastRead
    }

    private func isCurrent(_ choice: MarkAllChoice) -> Bool {
        choice.scope == scope && choice.includesMutedTopics == includesMutedTopics
    }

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
    /// mark-all-read acts on, so the header and that button read it. Zero
    /// until a load has read it for this scope.
    var scopeUnreadCount: Int { markAllChoice?.unreadCount ?? 0 }
    private(set) var failure: String?
    private(set) var hasLoaded = false
    /// Bumped by every load that finishes. The detail view watches it to
    /// notice a sync deleting the message it shows (#6).
    private(set) var revision = 0
    /// The order `groups` is in, read from the settings at each load.
    private(set) var order: MessageOrder = .newestFirst

    // MARK: Pages (#23)

    /// Whether there are messages older than the loaded pages. The list
    /// draws a loading row at its older end while there are.
    private(set) var hasOlderMessages = false
    /// The whole topic is loaded and it's at the per-topic cap (#52), so the
    /// older end says why the history stops there. Only for a topic's own
    /// list with no search or filter: there the count is the topic's.
    private(set) var reachedTopicLimit = false
    /// Pages of `fetchLimit` rows the list holds. Every reload (sync, a
    /// streamed message, a read-state change) refetches these and no more,
    /// so its cost follows how far back the reader went, not the topic's
    /// size. Back to one with a new scope, filter, search or order.
    private(set) var pageCount = 1
    /// The pages `groups` was last loaded with. `loadOlder` asks for one more
    /// than this, so pages that haven't arrived aren't added to (#127).
    private var shownPageCount = 1
    private var isLoadingOlder = false
    /// The rows within `olderPageMargin` of the older end. A set, because
    /// the Mac reports visibility on every scroll tick.
    private var olderEdgeIDs: Set<MessageID> = []
    /// Rows already built, so a reload of many pages parses only what
    /// changed. Rebuilt from each load's rows, so it holds no more than the
    /// list does.
    private var rowCache: [MessageID: MessageRow] = [:]

    // MARK: Last-read marker (#8)

    /// The oldest message newer than the visit's marker, which the "New since
    /// you last read" divider sits against: above it oldest-first, below it
    /// newest-first. Nil unless the list has rows on both sides of the line,
    /// since a divider with nothing older under it says nothing.
    private(set) var dividerMessageID: MessageID?
    /// The scroll the view owes after the last load, if any.
    private(set) var scrollRequest: MessageScrollRequest?
    /// The topic's marker as it stood when the visit began. **Frozen for the
    /// visit**, so the divider doesn't creep down the list as the reader goes,
    /// and opening a message (which moves the stored marker) doesn't move it.
    /// A visit is one stay in one scope: it ends when the scope changes.
    private(set) var visitMarker: LastReadMarker?
    /// The scope the current visit is for. Nil before the first load.
    private var visitScope: MessageScope?
    /// Set when a visit starts, the filter or order changes, or a deep link
    /// arrives; spent by the next load. Sync reloads don't land, or a message
    /// arriving would yank the list away from where the reader is.
    private var landingOwed = false
    /// True from a landing request until the view says it scrolled. The rows
    /// on screen before that were never the reader's choice, so they mustn't
    /// count as seen: a newest-first list draws its newest rows first.
    private var awaitingScroll = false
    private var landingMessageID: MessageID?
    /// Whether the reader has scrolled in this visit. Rows only count as seen
    /// once they have: a list that merely appeared isn't one they read. The
    /// iPad and Mac open on the global Unread view, and counting what it
    /// showed at launch moved every topic's marker past its new messages
    /// before the reader had chosen anything.
    private var readerHasScrolled = false
    private var scrollToken = 0
    /// Rows on screen now, as the view reports them.
    private var visibleIDs: Set<MessageID> = []
    /// Marker reads and writes, in the order they were asked for. The visit's
    /// freeze has to run after the previous visit's last advance and before
    /// this visit's first open, and a deep link (#13) asks for all three
    /// within one update.
    private var markerQueue: Task<Void, Never>?

    /// The message last opened. Layered over the query, never written to the
    /// store, so a message marked read on open stays listed (and highlighted)
    /// under the Unread filter until another message or scope is chosen.
    /// Pondscroll's `stickyArticleID`.
    private(set) var stickyMessageID: MessageID?

    /// What the last load to finish read for Mark All as Read, and for what.
    private var lastRead: MarkAllChoice?
    private var loadToken = 0
    /// Awaited once a load has read and built its rows, before it checks that
    /// it's still the newest. For tests, which need one load to end before
    /// another (#127). Nil in the app.
    @ObservationIgnored var willApplyLoad: (@MainActor () async -> Void)?
    private(set) var pendingSearch: Task<Void, Never>?

    init(
        messages: any MessageStore,
        session: ReadingSessionStore? = nil,
        settings: AppSettings? = nil,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { .now },
        searchDelay: Duration = MessageListModel.searchDebounce
    ) {
        self.messages = messages
        self.session = session
        self.settings = settings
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
            includesMutedTopics: includesMutedTopics,
            searchText: searchText,
            limit: Self.fetchLimit * pageCount
        )
    }

    /// Only a priority inbox leaves muted topics out, and only while the
    /// reader hasn't asked for them (#41). Unread and a muted topic's own
    /// list show them, as before.
    var includesMutedTopics: Bool {
        Self.includesMutedTopics(in: scope, settings: settings)
    }

    /// The rule above for any scope, for the sidebar's Mark All as Read on
    /// an inbox (#62), which marks what that inbox shows whether or not it's
    /// the one open.
    static func includesMutedTopics(in scope: MessageScope, settings: AppSettings?) -> Bool {
        guard case .priority = scope else { return true }
        return settings?.priorityInboxesIncludeMuted ?? false
    }

    // MARK: - Selection

    /// Returns whether the scope moved, which is what tells the view a reload
    /// is owed. Clears the sticky message, which belongs to the old scope,
    /// and ends the visit: what was seen there is written to the markers, and
    /// the new scope's marker is frozen for the divider.
    @discardableResult
    func setScope(_ newScope: MessageScope) -> Bool {
        guard newScope != scope else { return false }
        endVisit()
        scope = newScope
        stickyMessageID = nil
        resetPages()
        beginVisit()
        return true
    }

    /// Opening a message moves its topic's marker up to it (#8). After the
    /// visit's freeze, by way of the queue, so the divider is drawn from where
    /// the reader was before this open.
    func open(_ id: MessageID) {
        stickyMessageID = id
        enqueueAdvance([id])
    }

    /// Changing the filter changes which rows are around the divider, so the
    /// next load lands again.
    func setReadFilter(_ filter: ReadFilter) {
        guard filter != readFilter else { return }
        readFilter = filter
        session?.setReadFilter(filter)
        landingOwed = true
        resetPages()
    }

    // MARK: - Last-read marker

    /// The next load scrolls to this message rather than the divider: the
    /// deep link a notification tap uses (#13). The divider keeps the visit's
    /// marker, so it's still drawn where the reader stopped.
    func land(on id: MessageID) {
        landingMessageID = id
        landingOwed = true
    }

    /// The next load lands again, as after an order change, on the newest
    /// page: a landing is computed from what's loaded.
    func requestLanding() {
        landingOwed = true
        resetPages()
    }

    /// The view performed `scrollRequest`. Rows it reports from here on are
    /// what the reader is looking at.
    func didLand(token: Int) {
        // A later landing is still on its way.
        guard token == scrollToken else { return }
        awaitingScroll = false
        // The rows the landing left on screen may be at the older end.
        if !visibleIDs.isDisjoint(with: olderEdgeIDs) { requestOlderPage() }
    }

    func rowVisibilityChanged(_ id: MessageID, isVisible: Bool) {
        if isVisible {
            visibleIDs.insert(id)
            if olderEdgeIDs.contains(id) { requestOlderPage() }
        } else {
            visibleIDs.remove(id)
        }
    }

    /// The listed messages in the order they're drawn, top to bottom.
    var rowIDs: [MessageID] {
        groups.flatMap(\.rows).map(\.id)
    }

    /// The rows on screen, top to bottom. Space pages from these (#16).
    var onScreenRowIDs: [MessageID] {
        rowIDs.filter(visibleIDs.contains)
    }

    /// The message Next (`offset` 1) or Previous (-1) opens (#16): the one
    /// beside `anchor`, which is the open message, or else the sticky one the
    /// reader just closed. With neither, the top row on screen for Next and
    /// the bottom one for Previous, so the keyboard starts where the eye is
    /// rather than at the top of a list the landing scrolled away from.
    func adjacentMessage(to anchor: MessageID?, offset: Int) -> MessageID? {
        Self.adjacent(in: rowIDs, to: anchor ?? stickyMessageID, onScreen: onScreenRowIDs, offset: offset)
    }

    /// Whether Next or Previous past the end of the loaded rows would go to
    /// an older page (#23): Next newest-first, Previous oldest-first.
    func adjacentNeedsOlderPage(to anchor: MessageID?, offset: Int) -> Bool {
        guard hasOlderMessages, adjacentMessage(to: anchor, offset: offset) == nil else { return false }
        return (order == .newestFirst) == (offset > 0)
    }

    nonisolated static func adjacent(
        in ids: [MessageID],
        to anchor: MessageID?,
        onScreen: [MessageID],
        offset: Int
    ) -> MessageID? {
        if let anchor, let index = ids.firstIndex(of: anchor) {
            let target = index + offset
            return ids.indices.contains(target) ? ids[target] : nil
        }
        let start = offset > 0 ? (onScreen.first ?? ids.first) : (onScreen.last ?? ids.last)
        return start
    }

    /// The reader scrolled the list (any scroll phase after the landing:
    /// the landing's own scroll is over by then).
    func readerScrolled() {
        guard !awaitingScroll else { return }
        readerHasScrolled = true
    }

    /// Moves the markers up to the newest row on screen, once the reader has
    /// scrolled in this visit. The view calls it when a scroll settles, when
    /// the app goes to the background and when the detail opens, and a scope
    /// change calls it on the way out. "On screen" rather than "scrolled
    /// past": newest-first, the reader goes up from the divider, so nothing
    /// ever scrolls past in the reading direction. The store keeps it
    /// forward only.
    func commitSeen() {
        guard readerHasScrolled, !awaitingScroll, !landingOwed, !visibleIDs.isEmpty else { return }
        enqueueAdvance(Array(visibleIDs))
    }

    /// Waits for every marker read and write asked for so far. For tests and
    /// for `load`.
    func settleMarkers() async {
        await markerQueue?.value
    }

    private func beginVisit() {
        visitScope = scope
        visitMarker = nil
        dividerMessageID = nil
        visibleIDs = []
        readerHasScrolled = false
        landingOwed = true
        let scope = scope
        enqueue { [weak self] in
            guard let self, case .subscription(let id) = scope else { return }
            let marker = try? await self.messages.lastReadMarker(for: id)
            guard self.visitScope == scope else { return }
            self.visitMarker = marker
        }
    }

    private func endVisit() {
        commitSeen()
        visibleIDs = []
        awaitingScroll = false
        visitScope = nil
    }

    /// A failed advance is dropped: the marker is a convenience, and the next
    /// open or scroll writes it again.
    private func enqueueAdvance(_ ids: [MessageID]) {
        enqueue { [weak self] in
            try? await self?.messages.advanceLastRead(to: ids)
        }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = markerQueue
        markerQueue = Task {
            await previous?.value
            await work()
        }
    }

    /// The oldest message newer than the marker, when `newestFirst` has rows
    /// on both sides of it. Newest first in, whatever the display order.
    nonisolated static func dividerMessageID(in newestFirst: [MessageSnapshot], marker: LastReadMarker?) -> MessageID? {
        guard let marker else { return nil }
        let new = newestFirst.filter(marker.isNew)
        guard !new.isEmpty, new.count < newestFirst.count else { return nil }
        return new.min { $0.time < $1.time }?.id
    }

    /// Where a landing goes. A requested message wins if it's listed, then
    /// the divider. Without one, newest-first starts at the top. Oldest-first
    /// starts at the top while there's something new to read from the start,
    /// and at the newest message when everything listed is behind the marker.
    nonisolated static func landingTarget(
        order: MessageOrder,
        newestFirst rows: [MessageSnapshot],
        divider: MessageID?,
        requested: MessageID?,
        marker: LastReadMarker?
    ) -> MessageScrollTarget {
        if let requested, rows.contains(where: { $0.id == requested }) {
            return .message(requested)
        }
        if divider != nil { return .divider }
        switch order {
        case .newestFirst:
            return .top
        case .oldestFirst:
            guard let marker, !rows.isEmpty, !rows.contains(where: marker.isNew) else { return .top }
            return .bottom
        }
    }

    // MARK: - Loading

    private func resetPages() {
        pageCount = 1
        shownPageCount = 1
    }

    /// Starts on the next page unless one is on its way. Not while a landing
    /// is: oldest-first, the list draws its oldest rows before it scrolls.
    private func requestOlderPage() {
        guard hasOlderMessages, !isLoadingOlder, !awaitingScroll else { return }
        Task { await loadOlder() }
    }

    /// Adds the next page of older messages (#23). Oldest-first, it goes in
    /// above the rows on screen, so the top one is held where it was.
    func loadOlder() async {
        guard hasOlderMessages, !isLoadingOlder else { return }
        isLoadingOlder = true
        let wanted = shownPageCount + 1
        pageCount = wanted
        await load(keepingPlace: true)
        isLoadingOlder = false
        // Not on screen: overtaken by a newer load that's still running, or
        // failed (#127, F-5f08ac5a5c). The older edge is still the old page's,
        // so asking again from here added a page each time messages kept
        // arriving, up to the whole stored history. The next row to report
        // itself asks again.
        guard shownPageCount >= wanted else { return }
        // Still at the end: a short page, or a fast scroll.
        if !awaitingScroll, !visibleIDs.isDisjoint(with: olderEdgeIDs) { requestOlderPage() }
    }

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
        await load(keepingPlace: false)
    }

    private func load(keepingPlace: Bool) async {
        loadToken += 1
        let token = loadToken
        let query = self.query
        if visitScope != query.scope {
            // The first load, or the first since a visit ended.
            beginVisit()
        }
        let order = settings?.messageOrder ?? .newestFirst
        // A deep link's message is listed even under Unread when it's been
        // read already, so there's a row to land on. It's about to be opened,
        // which would make it the sticky message anyway.
        if landingOwed, let landing = landingMessageID {
            stickyMessageID = landing
        }
        // The visit's marker freeze, and any advance before it.
        await settleMarkers()

        do {
            // Before the rows (#138, F-0d4ed5c83f). The store does other work
            // between these calls, and between a search's chunks, so a message
            // can arrive during a load. Read first, the cutoffs leave it
            // unread. Read after, they covered a message that wasn't listed.
            let cutoffs = try await messages.readCutoffs(in: query.scope, includingMuted: query.includesMutedTopics)
            // Straight after them, so the number on the button is what they
            // mark, but for a message that arrives between these two calls.
            // The arrival's own reload corrects that.
            let scopeUnread: Int = switch query.scope {
            case .all: try await messages.unreadCounts().total
            case .subscription(let id): try await messages.unreadCounts().count(for: id)
            // The sidebar's count for the inbox, so the two can't disagree.
            case .priority(let priority):
                try await messages.unreadCount(priority: priority, includingMuted: query.includesMutedTopics)
            }
            // One more than the pages, to know whether there's an older one.
            var probe = query
            probe.limit += 1
            var results = try await messages.messages(matching: probe)
            let hasOlder = results.count > query.limit
            if hasOlder { results.removeLast() }

            if let sticky = try await stickyMessage(missingFrom: results, query: query) {
                results = Self.splice(sticky, into: results)
            }

            let built = await MessageRow.rows(for: results, reusing: rowCache)
            // Kept even if a newer load has started, so that load doesn't
            // build the same rows again. Under a flood of arrivals each load
            // could otherwise be overtaken before the slow rows were done.
            rowCache = built
            await willApplyLoad?()

            // A newer load started while this one was in the store, or while
            // its rows were being built.
            guard token == loadToken else { return }
            shownPageCount = query.limit / Self.fetchLimit

            let divider = query.scope == visitScope
                ? Self.dividerMessageID(in: results, marker: visitMarker)
                : nil
            var rows = results.compactMap { built[$0.id] }
            if order == .oldestFirst { rows.reverse() }
            // The older end: the bottom newest-first, the top oldest-first.
            let olderEnd = order == .newestFirst ? rows.suffix(Self.olderPageMargin) : rows.prefix(Self.olderPageMargin)
            olderEdgeIDs = hasOlder ? Set(olderEnd.map(\.id)) : []
            hasOlderMessages = hasOlder
            reachedTopicLimit = if case .subscription = query.scope,
                                   !hasOlder, !query.unreadOnly, query.normalizedSearchText == nil {
                results.count >= RetentionRules.defaultMessagesPerTopic
            } else {
                false
            }
            // Read before `groups` changes, from the rows the reader sees.
            let keep = keepingPlace && order == .oldestFirst && self.order == .oldestFirst
                ? onScreenRowIDs.first
                : nil
            self.order = order
            dividerMessageID = divider
            if landingOwed {
                landingOwed = false
                awaitingScroll = true
                scrollToken += 1
                scrollRequest = MessageScrollRequest(
                    target: Self.landingTarget(
                        order: order,
                        newestFirst: results,
                        divider: divider,
                        requested: landingMessageID,
                        marker: visitMarker
                    ),
                    token: scrollToken
                )
                landingMessageID = nil
            } else if let keep {
                awaitingScroll = true
                scrollToken += 1
                scrollRequest = MessageScrollRequest(target: .keep(keep), token: scrollToken)
            }
            matchCount = rows.count
            lastRead = MarkAllChoice(
                scope: query.scope,
                includesMutedTopics: query.includesMutedTopics,
                cutoffs: cutoffs,
                unreadCount: scopeUnread
            )
            groups = MessageGrouping.groups(for: rows, now: now(), calendar: calendar)
            failure = nil
        } catch is CancellationError {
            // A search the reader has typed past (#124). The one that replaces
            // it may not have started yet, so this isn't a failure to show.
            return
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
        switch query.scope {
        case .all: break
        case .subscription(let id): if message.subscriptionID != id { return nil }
        case .priority(let priority): if message.priority != priority { return nil }
        }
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

    /// Marks the scope read up to the newest message the list had loaded, in
    /// each topic (#83). Nothing if `choice` isn't for the scope on screen any
    /// more (#127): a notification tap can change it under an open
    /// confirmation.
    /// The scope, not the query: the search field doesn't narrow it, and the
    /// confirmation says so.
    ///
    /// Clears the sticky message. It's there as a chance to mark one message
    /// unread again, and "mark everything read" is the reader saying they're
    /// done with the list, which should then be empty under Unread.
    ///
    /// Through `AllReadMarker`, which reloads the sidebar after (#62).
    func markAllRead(_ choice: MarkAllChoice) async {
        guard isCurrent(choice), !choice.cutoffs.isEmpty else { return }
        do {
            try await messages.markAllRead(through: choice.cutoffs)
        } catch {
            failure = error.localizedDescription
            return
        }
        await didMarkAllRead(coveringScope: isCurrent(choice))
    }

    /// After any mark all read, from the bar or the sidebar (#62). The rows
    /// change either way. When what was marked covers this list's scope,
    /// it's the reader saying they're done with it, as with the bar's.
    func didMarkAllRead(coveringScope: Bool) async {
        if coveringScope {
            stickyMessageID = nil
            // "I'm done" takes the divider away rather than leaving it over
            // messages that are now behind the marker.
            if case .subscription(let id) = scope {
                visitMarker = try? await messages.lastReadMarker(for: id)
            }
        }
        await load()
    }
}
