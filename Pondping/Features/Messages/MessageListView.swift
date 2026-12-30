//
//  MessageListView.swift
//  Pondping
//

import os
import SwiftUI

/// Pane 2, the message list (#7). Adapted from Pondscroll's `ArticleListView`.
///
/// Top to bottom: the scope's title, its unread count, an optional search
/// field, then date-grouped rows. A floating bar at the bottom has mark all
/// read, the Unread/All filter, search and the text options.
///
/// Nothing here reads a `ModelContext`: everything comes from
/// `MessageListModel` over `MessageStore`.
struct MessageListView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    /// The window's, so ⌘Z undoes a delete on the Mac (#42).
    @Environment(\.undoManager) private var undoManager

    let scope: MessageScope
    /// The detail column's stack, owned by `RootView` so a scope change can
    /// pop it. Watched here: a push is how the list learns the sticky message.
    @Binding var path: [MessageID]
    /// A message a launch restore wants opened, pushed from here because the
    /// destination for `MessageID` is declared here (Pondscroll's
    /// `pendingArticleID`, see `RootView`).
    @Binding var pendingMessageID: MessageID?

    @State private var isSearching = false
    /// What the open Mark All as Read confirmation would mark, taken as it
    /// opened (#127). Nil while none is open.
    @State private var markAllChoice: MessageListModel.MarkAllChoice?
    @FocusState private var isSearchFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Whether this view instance has loaded. Per view, not the model's
    /// `hasLoaded`: sync reloads the model in the background (`AppEnvironment`),
    /// and a UI-test fixture seeded around that left an iPhone's first Pane 2
    /// showing a half-seeded count. A pop back from the detail keeps the
    /// instance, so it still doesn't load twice.
    @State private var hasLoadedHere = false
    /// The last `MessageScrollRequest` this view performed. A request can be
    /// published while the view isn't built (a sync reload while an iPhone
    /// shows Pane 1), so it's performed when the view gets to it, once.
    @State private var performedScrollToken: Int?
    /// Whether the list is on screen, so `pendingMessageID` waits until it
    /// is (#25). A cold-launch tap on an iPhone set the pending message while
    /// the collapsed split view still showed the sidebar. The list was built,
    /// but its stack wasn't on screen, and the pushed message was dropped
    /// silently, leaving the reader on the topic.
    @State private var isOnScreen = false
    #if os(macOS)
    /// Which rows are on screen, from their frames (#16). Not observed: it
    /// changes on every scroll tick and only reports to the model.
    @State private var rowFrames = RowFrameTracker()
    #endif

    /// Scroll ids for the targets that aren't message rows.
    private static let topID = "messages.top"
    private static let dividerID = "messages.lastReadDivider"

    private var model: MessageListModel { environment.messageList }

    /// The list's size and family (#9) times Dynamic Type. Reading
    /// `environment.settings` here is what makes a change apply live.
    private var typography: ListTypography {
        var typography = environment.settings.listTypography
        typography.dynamicTypeSize = dynamicTypeSize
        return typography
    }

    var body: some View {
        @Bindable var model = environment.messageList

        ScrollViewReader { proxy in
            scrollingList(searchText: $model.searchText, proxy: proxy)
        }
    }

    private func scrollingList(searchText: Binding<String>, proxy: ScrollViewProxy) -> some View {
        list(searchText: searchText)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Palette.background)
            .accessibilityIdentifier("messages.root")
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .listSectionSpacing(Spacing.tight)
            #endif
            .navigationDestination(for: MessageID.self) { id in
                MessageDetailView(messageID: id, path: $path)
            }
            // Sync reloads the list itself after it writes (`AppEnvironment`),
            // so nothing here reloads afterwards.
            .refreshable {
                await environment.sync.refresh()
            }
            // Overlay first, bar second, so the empty state can't paint over
            // the bar or take it out of the accessibility tree (Pondscroll).
            .overlay {
                emptyState.allowsHitTesting(false)
            }
            .safeAreaInset(edge: .bottom) {
                // The undo banner (#42) rides on the bar, so it never covers
                // the bar's search field and buttons. Nothing to undo, it
                // takes no room. Every delete ends here: the detail's closes
                // itself.
                VStack(spacing: 0) {
                    UndoBanner()
                    bottomBar
                }
            }
            // The confirmation names the scope it was opened on (#127).
            .onChange(of: scope) {
                markAllChoice = nil
            }
            .task(id: scope) {
                // Pushing the detail is a disappearance for this pane, so the
                // task reruns on the way back. The guard stops that from
                // reloading a scope that hasn't moved (Pondscroll).
                if model.setScope(scope) || !hasLoadedHere {
                    hasLoadedHere = true
                    await model.load()
                }
                performScroll(model.scrollRequest, proxy: proxy)
                restorePendingMessage()
            }
            .onChange(of: model.scrollRequest) { _, request in
                performScroll(request, proxy: proxy)
            }
            .modifier(ScrollSettleTracking(model: model))
            #if os(macOS)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                rowFrames.viewportChanged(frame, model: model)
            }
            #endif
            .focusedSceneValue(\.messageListActions, listActions(proxy: proxy))
            // Space pages, as in Safari and Mail. Here rather than in the
            // menu: a menu item's key equivalent would beat the search field
            // to the key (`PondpingCommands`).
            .onKeyPress(.space, phases: [.down, .repeat]) { press in
                page(down: !press.modifiers.contains(.shift), proxy: proxy)
                return .handled
            }
            .onChange(of: environment.settings.messageOrder) {
                model.requestLanding()
                Task { await model.load() }
            }
            .onChange(of: pendingMessageID) { _, _ in
                restorePendingMessage()
            }
            .onAppear {
                isOnScreen = true
                restorePendingMessage()
            }
            .onDisappear { isOnScreen = false }
            .onChange(of: path) { oldPath, newPath in
                if let opened = newPath.last {
                    model.commitSeen()
                    model.open(opened)
                } else if let closed = oldPath.last {
                    revealClosedMessage(closed, proxy: proxy)
                }
                Task { await reload() }
            }
            .onChange(of: model.searchText) {
                model.searchTextChanged()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    // A list left open across midnight has a TODAY that isn't.
                    Task { await model.load() }
                case .background:
                    // The process may not come back. The visit carries on,
                    // so returning doesn't jump the list.
                    model.commitSeen()
                default:
                    break
                }
            }
    }

    // MARK: - The list

    /// No selection on either platform. On the Mac the rows are buttons
    /// rather than selectable links; see `rowLink(_:label:)` (#22).
    private func list(searchText: Binding<String>) -> some View {
        List {
            listContent(searchText: searchText)
        }
    }

    @ViewBuilder
    private func listContent(searchText: Binding<String>) -> some View {
        headerSection(searchText: searchText)

        if model.order == .oldestFirst {
            olderPageRow
        }
        ForEach(model.groups) { group in
            #if os(macOS)
            // The date as the section's first row, not its header (#22). An
            // AppKit `List` floats section headers in a view hung off the
            // scroll view rather than the row, so the heading's accessibility
            // parent was the wrong element. VoiceOver landed on it and could
            // move neither on nor back, and the whole list was unreachable
            // past the first date. The price is that dates don't stick to the
            // top while scrolling on the Mac.
            Section {
                groupTitle(group)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
                groupRows(group)
            }
            #else
            Section {
                groupRows(group)
            } header: {
                groupTitle(group)
            }
            #endif
        }
        if model.order == .newestFirst {
            olderPageRow
        }
    }

    /// At the older end while there are older messages (#23). The rows near
    /// it fetch the next page (`MessageListModel.rowVisibilityChanged`), so
    /// this is what a fast scroll catches up with, not the trigger. Once the
    /// oldest message of a topic at the cap is loaded, a note in its place
    /// says why there's nothing older (#52): the cap can delete unread
    /// messages, which mustn't happen silently.
    @ViewBuilder
    private var olderPageRow: some View {
        if model.hasOlderMessages {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.tight)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .accessibilityLabel("Loading older messages")
                .accessibilityIdentifier("messages.olderPage")
        } else if model.reachedTopicLimit {
            Text("Pondping keeps a topic's newest \(RetentionRules.defaultMessagesPerTopic.formatted()) messages. Older ones are removed, even unread ones.")
                .font(typography.messageSource)
                .foregroundStyle(Palette.tertiaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.tight)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("messages.topicLimit")
        }
    }

    private func groupTitle(_ group: MessageGroup) -> some View {
        Text(group.title)
            .font(typography.dateHeader)
            .foregroundStyle(Palette.tertiaryText)
            .textCase(nil)
            .listRowInsets(Self.groupHeaderInsets)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("messages.group")
    }

    #if DEBUG
    /// How many times a row was built, for `MessageListRowTests` (#132).
    static var rowsBuilt = 0
    #endif

    /// The rows, with the last-read divider at its place among them.
    ///
    /// **Two runs of rows with the divider between, not an `if` around each
    /// row (#132).** With the `if`, a row could be one view or two, so SwiftUI
    /// built every loaded row, not only the ones on screen, to count them each
    /// time the list reloaded: about 20 ms for each reload on an M1 iPad,
    /// which dropped frames while messages arrived during a scroll. Keep
    /// `rowView` exactly one view for the same reason. `MessageListRowTests`
    /// counts them.
    @ViewBuilder
    private func groupRows(_ group: MessageGroup) -> some View {
        let runs = group.runs(aroundDividerAt: model.dividerMessageID, order: model.order)
        ForEach(runs.above) { rowView($0) }
        if runs.hasDivider {
            lastReadDivider
        }
        ForEach(runs.below) { rowView($0) }
    }

    private func headerSection(searchText: Binding<String>) -> some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                // Labelled explicitly: AppKit reports an empty label for a
                // `Text` that carries only an identifier (#5).
                Text(title)
                    .font(typography.listTitle)
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("messages.title")
                Text(subtitle)
                    .font(typography.listSubtitle)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityLabel(subtitle)
                    .accessibilityIdentifier("messages.subtitle")

                if isSearching {
                    searchField(text: searchText)
                        .padding(.top, Spacing.small)
                }
            }
            .listRowInsets(Self.headerInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .selectionDisabled()
            .id(Self.topID)

            if case .subscription(let id) = scope, environment.missedMessages.topics.contains(id) {
                missedNotice(id)
            }
        }
    }

    /// Says that the server left out this topic's oldest messages (#109),
    /// until the reader dismisses it. A row and not a banner over the list, so
    /// it can grow with the text size. The list may open further down, so the
    /// topic's row in the sidebar carries a mark as well.
    private func missedNotice(_ subscriptionID: UUID) -> some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Palette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text("Older messages were missed")
                    .fontWeight(.semibold)
                    .foregroundStyle(Palette.primaryText)
                    .accessibilityIdentifier("messages.missed")
                Text("There were too many for the server to send at once, so it left out the oldest. Pondping can't fetch them. Check your server, or whatever publishes to this topic.")
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("messages.missed.detail")
                Button {
                    environment.missedMessages.dismiss(subscriptionID)
                } label: {
                    Text("Dismiss")
                        .fontWeight(.semibold)
                        .foregroundStyle(Palette.accent)
                        .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("messages.missed.dismiss")
            }
        }
        .font(typography.listSubtitle)
        .listRowInsets(Self.headerInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .selectionDisabled()
    }

    private var rule: some View {
        Rectangle()
            .fill(Palette.accent)
            .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
    }

    /// "New since you last read" (#8), with an arrow toward the new messages.
    private var lastReadDivider: some View {
        // A `Text` and an `Image` rather than a `Label`: in a list row the
        // label's title was squeezed to nothing and wrapped down into a row
        // 280 points tall, with only the arrow showing.
        HStack(spacing: Spacing.small) {
            rule
            HStack(spacing: Spacing.tight) {
                Image(systemName: model.order == .newestFirst ? "arrow.up" : "arrow.down")
                Text("New since you last read")
                    .lineLimit(1)
            }
            .font(typography.dateHeader)
            .foregroundStyle(Palette.accent)
            .fixedSize()
            rule
        }
        .listRowInsets(Self.groupHeaderInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .selectionDisabled()
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(model.order == .newestFirst
            ? "New since you last read, above"
            : "New since you last read, below")
        .accessibilityIdentifier("messages.lastReadDivider")
        .id(Self.dividerID)
    }

    // MARK: - Metrics

    /// One vertical rhythm with a shared leading edge, as in Pondscroll: a
    /// plain `List`'s default insets are built for settings, not a feed.
    private static let headerInsets = EdgeInsets(top: Spacing.small, leading: Spacing.large, bottom: Spacing.tight, trailing: Spacing.large)
    private static let groupHeaderInsets = EdgeInsets(top: Spacing.small, leading: Spacing.large, bottom: Spacing.tight, trailing: Spacing.large)
    private static let rowInsets = EdgeInsets(top: Spacing.small, leading: Spacing.large, bottom: Spacing.small, trailing: Spacing.large)

    private var title: String {
        switch scope {
        case .all: "Unread"
        case .subscription(let id): environment.sidebar.topic(id: id)?.title ?? "Topic"
        case .priority(let priority): PriorityInbox(rawValue: priority)?.title ?? "Unread"
        }
    }

    /// `N unread` normally, the match count while a search is active.
    /// `NavigationTests` reads the unread form.
    private var subtitle: String {
        if isSearching, model.query.normalizedSearchText != nil {
            // More pages behind these (#23).
            if model.hasOlderMessages { return "\(model.matchCount)+ matches" }
            return model.matchCount == 1 ? "1 match" : "\(model.matchCount) matches"
        }
        // Nothing while this scope's count isn't read yet, rather than a zero
        // or the previous scope's number (#127). A space keeps the height.
        guard model.markAllChoice != nil else { return " " }
        return model.scopeUnreadCount == 1 ? "1 unread" : "\(model.scopeUnreadCount) unread"
    }

    private func searchField(text: Binding<String>) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Palette.tertiaryText)
            TextField("Search", text: text)
                .textFieldStyle(.plain)
                .foregroundStyle(Palette.primaryText)
                .focused($isSearchFocused)
                .submitLabel(.search)
                .accessibilityIdentifier("messages.search.field")
                #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif
            if !text.wrappedValue.isEmpty {
                Button {
                    text.wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Palette.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("messages.search.clear")
            }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .background(Palette.selection, in: .rect(cornerRadius: Metrics.cornerRadius * 2))
        .accessibilityElement(children: .contain)
    }

    // MARK: - Rows

    private func rowView(_ row: MessageRow) -> some View {
        #if DEBUG
        Self.rowsBuilt += 1
        #endif
        let message = row.message
        return rowLink(message.id) {
            HStack(alignment: .top, spacing: Spacing.medium) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                        if scope.spansTopics {
                            Text(topicTitle(for: message).localizedUppercase)
                                .font(typography.messageSource)
                                .foregroundStyle(Palette.secondaryText)
                                .lineLimit(1)
                        }
                        PriorityBadge(priority: message.priority, font: typography.messageTag)
                        Spacer(minLength: Spacing.small)
                        Text(message.time, format: .dateTime.hour().minute())
                            .font(typography.messageTime)
                            .foregroundStyle(Palette.secondaryText)
                            .monospacedDigit()
                            .fixedSize()
                    }

                    Text(row.headline)
                        .font(typography.messageTitle)
                        .fontWeight(message.isRead ? .regular : .semibold)
                        .foregroundStyle(message.isRead ? Palette.secondaryText : Palette.primaryText)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    if let preview = row.preview {
                        Text(preview)
                            .font(typography.messagePreview)
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(2)
                    }

                    if !row.tagWords.isEmpty {
                        MessageTags(words: row.tagWords, font: typography.messageTag)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let thumbnail = thumbnailURL(for: message) {
                    // A downloaded image (#10). Only from the local copy: a
                    // row never fetches anything.
                    AttachmentImage(url: thumbnail, maxPixelSize: 192, contentMode: .fill)
                        .frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
                        .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(for: row))
        }
        .listRowInsets(Self.rowInsets)
        .listRowSeparator(.hidden)
        .modifier(rowVisibility(message.id))
        // The sticky message stays highlighted on return from the detail.
        .listRowBackground(message.id == model.stickyMessageID ? Palette.selection : Color.clear)
        .accessibilityIdentifier("messages.row.\(message.ntfyID)")
        #if os(iOS)
        // Not on the Mac (#22): AppKit made the swipe the cell's default
        // action, so VO-Space on a row marked it read instead of opening it.
        // The context menu, Mark as Read (⇧⌘U) and the accessibility action
        // below cover it there.
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await toggleRead(message) }
            } label: {
                Label(message.isRead ? "Unread" : "Read",
                      systemImage: message.isRead ? "circle" : "checkmark.circle")
            }
            .tint(Palette.accent)
        }
        // The other edge from Read (#42), and no full swipe, so a stray one
        // can't delete anything: the reader taps Delete. Undo is there either
        // way.
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await delete(message) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityIdentifier("messages.row.swipeDelete")
        }
        #endif
        // A Mac trackpad has no swipe worth relying on, and neither a keyboard
        // nor XCUITest reaches a custom accessibility action.
        .contextMenu {
            Button(message.isRead ? "Mark as Unread" : "Mark as Read") {
                Task { await toggleRead(message) }
            }
            Divider()
            Button("Delete", role: .destructive) {
                Task { await delete(message) }
            }
            .accessibilityIdentifier("messages.row.delete")
        }
        .accessibilityAction(named: message.isRead ? "Mark as unread" : "Mark as read") {
            Task { await toggleRead(message) }
        }
        .accessibilityAction(named: "Delete") {
            Task { await delete(message) }
        }
    }

    /// Opens a message: a `NavigationLink` on iOS, a button on the Mac (#22).
    ///
    /// A Mac `List` opens a link row when the row is selected, and anything
    /// can select it: the arrow keys, and VoiceOver, which selects the row
    /// its cursor moves to. VoiceOver moving into the list opened the first
    /// message and covered the list, so the list couldn't be read at all. A
    /// button opens only when it's pressed: a click, or VO-Space. Next and
    /// Previous Message (⌥⌘↓ and ⌥⌘↑) are the keyboard's way through.
    ///
    /// The button also gives the row a role AppKit knows. As a link's label
    /// with its children ignored, it had none and showed up as `AXUnknown`.
    @ViewBuilder
    private func rowLink(_ id: MessageID, @ViewBuilder label: () -> some View) -> some View {
        #if os(macOS)
        Button {
            path.append(id)
        } label: {
            label()
        }
        .buttonStyle(.plain)
        #else
        NavigationLink(value: id, label: label)
        #endif
    }

    private func topicTitle(for message: MessageSnapshot) -> String {
        environment.sidebar.topic(id: message.subscriptionID)?.title ?? "Unknown topic"
    }

    private func rowVisibility(_ id: MessageID) -> RowVisibilityTracking {
        #if os(macOS)
        RowVisibilityTracking(id: id, model: model, frames: rowFrames)
        #else
        RowVisibilityTracking(id: id, model: model)
        #endif
    }

    private static let thumbnailSize: CGFloat = 56

    private func thumbnailURL(for message: MessageSnapshot) -> URL? {
        guard let attachment = message.attachment,
              let file = environment.attachments.localFile(for: attachment),
              AttachmentKind.isImage(attachment, file: file) else { return nil }
        return file
    }

    private func accessibilityLabel(for row: MessageRow) -> String {
        let message = row.message
        var parts: [String] = []
        if scope.spansTopics { parts.append(topicTitle(for: message)) }
        if let priority = PriorityBadge.spokenName(message.priority) { parts.append(priority) }
        parts.append(message.time.formatted(date: .omitted, time: .shortened))
        parts.append(row.headline)
        if let preview = row.preview { parts.append(preview) }
        if let attachment = message.attachment { parts.append("attachment, \(attachment.name)") }
        parts.append(message.isRead ? "read" : "unread")
        return parts.joined(separator: ", ")
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        HStack(spacing: Spacing.small) {
            Button {
                markAllChoice = model.markAllChoice
            } label: {
                Image(systemName: "checkmark.circle")
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(model.scopeUnreadCount == 0)
            .foregroundStyle(model.scopeUnreadCount == 0 ? Palette.tertiaryText : Palette.secondaryText)
            .accessibilityLabel("Mark all as read")
            .accessibilityIdentifier("messages.bar.markAllRead")
            // On the button, not the list (#35). A dialog's popover points at
            // the view it's attached to, and on the list that was the first
            // row, mid-screen. The menu bar's Mark All (#16) sets the same
            // flag, and the bar is on screen whenever the list is.
            .confirmationDialog(
                "Mark all as read?",
                isPresented: Binding(
                    get: { markAllChoice != nil },
                    set: { if !$0 { markAllChoice = nil } }
                ),
                titleVisibility: .visible,
                presenting: markAllChoice
            ) { choice in
                Button("Mark \(choice.unreadCount) as Read", role: .destructive) {
                    Task { await markAllRead(choice) }
                }
                .accessibilityIdentifier("messages.markAllRead.confirm")
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Every unread message in \(title) is marked read. The search field doesn't narrow this.")
            }

            Spacer(minLength: 0)

            // A segmented picker rather than Pondscroll's two icon buttons, so
            // the control #5's tests address (`messages.filter`) stays.
            Picker("Show", selection: Binding(
                get: { model.readFilter },
                set: { filter in
                    model.setReadFilter(filter)
                    Task { await model.load() }
                }
            )) {
                Text("Unread").tag(ReadFilter.unread)
                Text("All").tag(ReadFilter.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("messages.filter")

            Spacer(minLength: 0)

            Button {
                toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(isSearching ? Palette.accent : Palette.secondaryText)
            .accessibilityLabel(isSearching ? "Hide search" : "Search")
            .accessibilityIdentifier("messages.bar.search")

            // The list's own size and family (#9). The detail has its own.
            TypographyButton(target: .list, identifier: "messages.bar.typography")
        }
        .font(.title3)
        .padding(.horizontal, Spacing.large)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, Spacing.large)
        .padding(.bottom, Spacing.small)
        // No identifier on this container: it would overwrite every child's
        // (Pondscroll).
    }

    // MARK: - Empty states

    /// Plain `Text`s, not `ContentUnavailableView`, which merges its children
    /// into one element and drops identifiers (#5).
    @ViewBuilder
    private var emptyState: some View {
        if let failure = model.failure {
            emptyMessage("Couldn't read the store", detail: failure, systemImage: "exclamationmark.triangle")
        } else if model.hasLoaded, model.groups.isEmpty {
            if model.query.normalizedSearchText != nil {
                emptyMessage("No results", detail: "Nothing here matches “\(model.searchText)”.", systemImage: "magnifyingglass")
            } else if model.readFilter == .unread {
                emptyMessage("No unread messages", detail: "Everything here has been read.", systemImage: "checkmark.circle")
            } else {
                emptyMessage("Nothing here yet", detail: "Messages appear as they're published.", systemImage: "tray")
            }
        }
    }

    private func emptyMessage(_ title: String, detail: String, systemImage: String) -> some View {
        VStack(spacing: Spacing.small) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(Palette.tertiaryText)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .foregroundStyle(Palette.primaryText)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(Palette.secondaryText)
                .multilineTextAlignment(.center)
        }
        .padding(Spacing.section)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityIdentifier("messages.empty")
    }

    // MARK: - Actions

    /// The menu bar's view of this list (#16). Mark all and Find close the
    /// detail first: the confirmation and the search field are drawn on the
    /// list, which a pushed detail covers.
    private func listActions(proxy: ScrollViewProxy) -> MessageListActions {
        MessageListActions(
            markAllRead: model.scopeUnreadCount == 0 ? nil : {
                path.removeAll()
                markAllChoice = model.markAllChoice
            },
            isUnreadOnly: model.readFilter == .unread,
            setUnreadOnly: { unreadOnly in
                model.setReadFilter(unreadOnly ? .unread : .all)
                Task { await model.load() }
            },
            find: {
                path.removeAll()
                if isSearching {
                    isSearchFocused = true
                } else {
                    toggleSearch()
                }
                proxy.scrollTo(Self.topID, anchor: .top)
            }
        )
    }

    /// A page down puts the bottom row on screen at the top, and a page up
    /// puts the top row at the bottom, so one row carries over as a place
    /// to keep reading from. A row and not a distance: a `List` can only
    /// scroll to an id.
    private func page(down: Bool, proxy: ScrollViewProxy) {
        let onScreen = model.onScreenRowIDs
        if down {
            guard let last = onScreen.last else { return }
            proxy.scrollTo(last, anchor: .top)
        } else {
            guard let first = onScreen.first else { return }
            if first == model.rowIDs.first {
                proxy.scrollTo(Self.topID, anchor: .top)
            } else {
                proxy.scrollTo(first, anchor: .bottom)
            }
        }
    }

    /// Pushes the message a launch restore or deep link left waiting, once.
    private func restorePendingMessage() {
        guard let pending = pendingMessageID else { return }
        guard isOnScreen else {
            RoutingLog.logger.notice("list: pending message waits until the list is on screen")
            return
        }
        pendingMessageID = nil
        RoutingLog.logger.notice("list: pending message pushed, already open \(path == [pending])")
        if path == [pending] {
            // Already open, so `path` won't change and nothing reloads: load
            // here, so the deep link's landing happens (#8).
            Task { await model.load() }
        } else {
            path = [pending]
        }
    }

    /// Back from the detail, the message just read is on screen (#8). The
    /// Mac's `List` comes back at the top after a pop, and a deep link pushes
    /// the detail before its landing scroll has settled. No anchor, so a row
    /// already on screen (an iPhone's, after a tap) doesn't move.
    private func revealClosedMessage(_ id: MessageID, proxy: ScrollViewProxy) {
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(id)
        }
    }

    /// Performs a landing once (#8). Deferred a turn, because a `List`
    /// asked to scroll in the update that replaced its rows can scroll to
    /// where a row used to be. `didLand` waits a moment more, so the rows on
    /// screen before the scroll have reported themselves gone before
    /// anything counts as seen.
    private func performScroll(_ request: MessageScrollRequest?, proxy: ScrollViewProxy) {
        guard let request, request.token != performedScrollToken else { return }
        performedScrollToken = request.token
        Task { @MainActor in
            await Task.yield()
            switch request.target {
            case .top:
                proxy.scrollTo(Self.topID, anchor: .top)
            case .bottom:
                if let last = model.groups.last?.rows.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            case .divider:
                // Newest-first, the new messages are above it, so it goes low
                // on screen with them filling the space. Oldest-first, it goes
                // to the top with them below.
                proxy.scrollTo(Self.dividerID, anchor: model.order == .newestFirst ? UnitPoint(x: 0.5, y: 0.8) : .top)
            case .message(let id):
                proxy.scrollTo(id, anchor: .center)
            case .keep(let id):
                proxy.scrollTo(id, anchor: .top)
            }
            try? await Task.sleep(for: .milliseconds(300))
            model.didLand(token: request.token)
        }
    }

    private func toggleSearch() {
        isSearching.toggle()
        if isSearching {
            isSearchFocused = true
        } else {
            isSearchFocused = false
            model.searchText = ""
        }
    }

    /// Each read-state change reloads the sidebar too, so its counts follow
    /// (#5).
    private func toggleRead(_ message: MessageSnapshot) async {
        await model.toggleRead(message)
        await environment.sidebar.load()
    }

    /// The deleter reloads both panes, the badge and the menu bar (#42).
    private func delete(_ message: MessageSnapshot) async {
        await environment.deleter.delete([message.id], undoManager: MessageDeleter.menuUndoManager(undoManager))
    }

    /// The same path as the sidebar's Mark All as Read (#62).
    private func markAllRead(_ choice: MessageListModel.MarkAllChoice) async {
        await environment.allReadMarker.markOpenListRead(choice)
    }

    private func reload() async {
        await model.load()
        await environment.sidebar.load()
    }
}

/// The tags that aren't emoji, after a tag icon that says what the words are.
///
/// A grey symbol, not 🏷️: ntfy draws some tags as emoji, so an emoji here
/// would look like one of the message's own.
struct MessageTags: View {

    let words: [String]
    let font: Font

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
            Image(systemName: "tag")
                .accessibilityHidden(true)
            Text(words.joined(separator: " · "))
                .accessibilityLabel("Tags: \(words.joined(separator: ", "))")
        }
        .font(font)
        .foregroundStyle(Palette.tertiaryText)
    }
}

/// ntfy's priorities 1–5, drawn only when they aren't the default 3, the way
/// ntfy's own apps do.
struct PriorityBadge: View {

    let priority: Int
    let font: Font

    static func spokenName(_ priority: Int) -> String? {
        switch priority {
        case 5: "urgent priority"
        case 4: "high priority"
        case 2: "low priority"
        case 1: "minimum priority"
        default: nil
        }
    }

    var body: some View {
        if let symbol {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(color)
                .accessibilityLabel(Self.spokenName(priority) ?? "")
        }
    }

    /// `PriorityInbox`'s, so a message and its inbox (#41) look alike.
    private var symbol: String? {
        priority == 3 ? nil : PriorityInbox(rawValue: priority)?.symbol
    }

    private var color: Color {
        Self.color(priority)
    }

    static func color(_ priority: Int) -> Color {
        switch priority {
        case 5: Palette.urgent
        case 4: Palette.high
        default: Palette.tertiaryText
        }
    }
}

// MARK: - Seen tracking (#8)

/// A row mostly on screen counts as seen, for the last-read marker.
///
/// **From frames on macOS (#16).** On macOS 27 an AppKit-backed `List`
/// reports every row to `onScrollVisibilityChange` as visible, on screen or
/// not (50 of 50 in `LastReadTests`). Its rows' global frames are right,
/// though, and follow every scroll tick, so the Mac measures each row
/// against the list's own frame with `RowFrameTracker`. A row the table
/// recycles reports its last frame and then disappears, so it's dropped on
/// `onDisappear` rather than left counting as on screen.
private struct RowVisibilityTracking: ViewModifier {
    let id: MessageID
    let model: MessageListModel
    #if os(macOS)
    let frames: RowFrameTracker
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                frames.rowFrameChanged(id, frame: frame, model: model)
            }
            .onDisappear {
                frames.rowRemoved(id, model: model)
            }
        #else
        content.onScrollVisibilityChange(threshold: 0.6) { isVisible in
            model.rowVisibilityChanged(id, isVisible: isVisible)
        }
        #endif
    }
}

/// A scroll the reader made, and then its settling: what's on screen has been
/// seen.
///
/// **From the offset on macOS (#16).** There a scrolled `List` only ever
/// reported `idle → idle` to `onScrollPhaseChange`, under XCUITest's swipe.
/// Its scroll geometry does follow the scroll, so a change of offset is a
/// scroll (`ScrollSample`), and a quarter of a second without one is the
/// settling. The landing's own scroll is told apart by the model
/// (`awaitingScroll`), as on iOS.
private struct ScrollSettleTracking: ViewModifier {
    let model: MessageListModel
    #if os(macOS)
    @State private var settle: Task<Void, Never>?
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content.onScrollGeometryChange(for: ScrollSample.self, of: ScrollSample.init) { old, new in
            guard new.isReaderScroll(after: old) else { return }
            model.readerScrolled()
            settle?.cancel()
            settle = Task {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                model.commitSeen()
            }
        }
        #else
        content.onScrollPhaseChange { oldPhase, newPhase in
            if newPhase != .idle {
                model.readerScrolled()
            } else if oldPhase != .idle {
                model.commitSeen()
            }
        }
        #endif
    }
}

/// The parts of a scroll's geometry that tell a reader's scroll from the
/// list moving by itself (#16).
///
/// At launch the Mac's offset moves on its own, as the toolbar's inset
/// settles and the rows arrive. The first try counted every offset change
/// as the reader's, so the global Unread view the Mac opens on "scrolled",
/// and leaving it moved every topic's marker past its new messages: the
/// trap #8 fell into first. Only an offset that moves while the content,
/// its insets and the viewport stay put is the reader's.
struct ScrollSample: Equatable {
    var offset: CGFloat
    var contentHeight: CGFloat
    var insetTop: CGFloat
    var containerHeight: CGFloat

    init(_ geometry: ScrollGeometry) {
        offset = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        insetTop = geometry.contentInsets.top
        containerHeight = geometry.containerSize.height
    }

    init(offset: CGFloat, contentHeight: CGFloat, insetTop: CGFloat, containerHeight: CGFloat) {
        self.offset = offset
        self.contentHeight = contentHeight
        self.insetTop = insetTop
        self.containerHeight = containerHeight
    }

    func isReaderScroll(after previous: ScrollSample) -> Bool {
        offset != previous.offset
            && contentHeight == previous.contentHeight
            && insetTop == previous.insetTop
            && containerHeight == previous.containerHeight
    }
}
