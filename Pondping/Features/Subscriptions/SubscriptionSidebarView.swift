//
//  SubscriptionSidebarView.swift
//  Pondping
//

import SwiftUI

/// Pane 1: the subscription sidebar (#5). Adapted from Pondscroll's
/// `FeedSidebarView`.
///
/// Top to bottom: a failure banner (only when something failed), the big
/// **Unread** row, then one section per server with its topics. Nothing here reads a
/// `ModelContext`. The rows and every count come from `SidebarModel`.
struct SubscriptionSidebarView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// One line per name at the standard sizes, as a sidebar reads. At the
    /// accessibility sizes a name wraps instead (#17): on an iPad at AX5 a
    /// one-line name was cut to "Ba…".
    private var nameLineLimit: Int? {
        dynamicTypeSize.isAccessibilitySize ? nil : 1
    }
    @Binding var selection: MessageScope?
    /// The root view's one sheet slot: settings (the gear, on iOS and iPadOS
    /// only), add server, subscribe and rename. macOS reaches Settings
    /// through its own scene on ⌘,, as in Pondscroll: there
    /// `placement: .navigation` lands the gear in the window toolbar beside
    /// Pane 2's title rather than over the sidebar.
    @Binding var sheet: RootSheet?

    /// A destructive action waiting for its confirmation.
    @State private var pendingRemoval: PendingRemoval?
    /// A topic waiting for the reader to confirm critical alerts (#15).
    @State private var pendingCriticalAlerts: SidebarModel.TopicRow?
    /// Opted in, but the system's permission is off (#15).
    @State private var criticalAlertsNotAllowed = false

    private enum PendingRemoval: Identifiable {
        case server(id: UUID, host: String)
        case subscription(id: UUID, title: String)

        var id: UUID {
            switch self {
            case .server(let id, _), .subscription(let id, _): id
            }
        }
    }

    private var model: SidebarModel { environment.sidebar }
    private var sync: SyncEngine { environment.sync }
    private var settings: AppSettings { environment.settings }

    private var visibleSections: [SidebarModel.ServerSection] {
        model.visibleSections(
            sort: settings.sidebarSort,
            hidingRead: settings.hidesReadTopics,
            pinning: selection
        )
    }

    var body: some View {
        let sections = visibleSections
        let emptyState = model.emptyState(visibleTopicCount: sections.map(\.topics.count).reduce(0, +))

        List(selection: $selection) {
            headerSection
            unreadSection
            ForEach(sections) { section in
                serverSection(section)
            }
            if let emptyState {
                Section { emptyRow(emptyState) }
            }
        }
        .listStyle(.sidebar)
        #if os(iOS)
        // The focused selection's fill (#143). The Mac ignores a tint here and
        // has `focusedSelectionBackground()` on each row instead.
        .tint(Palette.focusedSelection)
        #endif
        // Pull-to-refresh on iOS and iPadOS. The Mac has the toolbar button
        // and ⌘R instead, since a sidebar there can't be pulled.
        .refreshable {
            await sync.refresh()
        }
        .confirmationDialog(
            removalTitle,
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { removal in
            Button(removalButton(removal), role: .destructive) {
                Task { await remove(removal) }
            }
            .accessibilityIdentifier("sidebar.confirmRemove")
        } message: { removal in
            Text(removalMessage(removal))
        }
        .confirmationDialog(
            pendingCriticalAlerts.map { "Turn On Critical Alerts for \u{201C}\($0.title)\u{201D}?" } ?? "",
            isPresented: Binding(get: { pendingCriticalAlerts != nil }, set: { if !$0 { pendingCriticalAlerts = nil } }),
            titleVisibility: .visible,
            presenting: pendingCriticalAlerts
        ) { topic in
            Button("Turn On") {
                Task {
                    let result = await environment.setCriticalAlerts(true, subscriptionID: topic.id)
                    criticalAlertsNotAllowed = result == .notAllowed
                }
            }
            .accessibilityIdentifier("sidebar.confirmCriticalAlerts")
        } message: { _ in
            Text(Self.criticalAlertsExplanation)
        }
        .alert("Critical Alerts Are Off for Pondping", isPresented: $criticalAlertsNotAllowed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This topic is opted in, but its messages can't break through until you allow critical alerts for Pondping in the system's notification settings.")
        }
        // No custom list background: the system sidebar material is Liquid
        // Glass, and painting over it would opt the chrome out.
        .accessibilityIdentifier("sidebar.root")
        .focusedSceneValue(\.topicActions, selectedTopicActions)
        .navigationTitle(AppInfo.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if !os(macOS)
            ToolbarItem(placement: .navigation) {
                Button {
                    sheet = .settings
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("sidebar.settings")
            }
            #endif
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await sync.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                // ⌘R is the View menu's Refresh (#16), which a toolbar
                // button's shortcut would shadow.
                .disabled(sync.isRefreshing)
                .accessibilityIdentifier("sidebar.refresh")
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                addMenu
            }
            ToolbarItem(placement: .primaryAction) {
                optionsMenu
            }
        }
    }

    // MARK: - Adding

    private var addMenu: some View {
        Menu {
            Button("Add Server…", systemImage: "server.rack") {
                sheet = .addServer
            }
            .accessibilityIdentifier("sidebar.addServer")
            Button("Subscribe to Topic…", systemImage: "plus.bubble") {
                sheet = .subscribe(serverID: nil)
            }
            .disabled(model.serverCount == 0)
            .accessibilityIdentifier("sidebar.subscribe")
        } label: {
            Label("Add", systemImage: "plus")
        }
        // Explicit: on the Mac a toolbar `Menu` reported an empty label (#17).
        .accessibilityLabel("Add")
        .accessibilityIdentifier("sidebar.add")
    }

    // MARK: - Removing

    private var removalTitle: String {
        switch pendingRemoval {
        case .server(_, let host): "Remove \(host)?"
        case .subscription(_, let title): "Unsubscribe from \(title)?"
        case nil: ""
        }
    }

    private func removalButton(_ removal: PendingRemoval) -> String {
        switch removal {
        case .server: "Remove Server"
        case .subscription: "Unsubscribe"
        }
    }

    private func removalMessage(_ removal: PendingRemoval) -> String {
        switch removal {
        case .server:
            "Its topics and their messages are deleted from this device, along with its sign-in."
        case .subscription:
            "Its messages are deleted from this device. The topic itself stays on the server."
        }
    }

    private func remove(_ removal: PendingRemoval) async {
        switch removal {
        case .server(let id, _):
            try? await environment.subscriptionManager.removeServer(id: id)
        case .subscription(let id, _):
            try? await environment.subscriptionManager.unsubscribe(id: id)
        }
    }

    // MARK: - Options

    /// Sort and hide-read in one menu, the way Mail and Reminders offer view
    /// options, rather than two toolbar buttons competing with the gear.
    private var optionsMenu: some View {
        @Bindable var settings = environment.settings
        return Menu {
            Picker("Sort By", selection: $settings.sidebarSort) {
                ForEach(SidebarSort.allCases) { sort in
                    Text(sort.displayName).tag(sort)
                }
            }
            .accessibilityIdentifier("sidebar.sort")
            Toggle("Hide Read Topics", isOn: $settings.hidesReadTopics)
                .accessibilityIdentifier("sidebar.hideRead")
        } label: {
            Label("View Options", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("sidebar.options")
    }

    // MARK: - Header

    /// Only a failure banner, and only when there is a failure. Pondscroll's
    /// title block carries its one host and last sync, but Pondping's held
    /// just the app's name, already in the navigation bar, and a server
    /// count the per-server section headers already make plain, so it was
    /// clutter (#39).
    @ViewBuilder
    private var headerSection: some View {
        // Shown, not swallowed: an in-memory store that vanishes at quit
        // would otherwise look like a sync bug forever (#4).
        if let failure = environment.startupFailure ?? model.loadFailure {
            Section {
                banner(failure)
                    .listRowSeparator(.hidden)
                    // A notice, not a destination.
                    .selectionDisabled()
            }
        }
    }

    private func banner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(Typography.serverStatus)
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.tight)
            .glassEffect(.regular, in: .rect(cornerRadius: Metrics.cornerRadius * 2))
            .accessibilityIdentifier("sidebar.banner")
    }

    // MARK: - Rows

    private var unreadSection: some View {
        Section {
            row(
                title: "Unread",
                font: Typography.sidebarSection,
                count: model.totalUnread,
                identifier: "sidebar.row.all"
            )
            .tag(MessageScope.all)
            .focusedSelectionBackground()
            .contextMenu {
                markAllReadButton(.scope(.all), unreadCount: model.totalUnread, identifier: "sidebar.inboxMarkRead.all")
            }
            // In the same section as Unread, since each is a slice of it
            // (#41). With every toggle off there are none, and the sidebar
            // is as it was.
            ForEach(settings.enabledPriorityInboxes) { inbox in
                row(
                    title: inbox.title,
                    font: Typography.sidebarSection,
                    count: model.unreadCount(for: inbox),
                    icon: (inbox.symbol, PriorityBadge.color(inbox.rawValue)),
                    identifier: Self.priorityRowIdentifier(inbox)
                )
                .tag(inbox.scope)
                .focusedSelectionBackground()
                .contextMenu {
                    markAllReadButton(
                        .scope(inbox.scope),
                        unreadCount: model.unreadCount(for: inbox),
                        identifier: "sidebar.inboxMarkRead.\(inbox.title.lowercased())"
                    )
                }
            }
        }
    }

    nonisolated static func priorityRowIdentifier(_ inbox: PriorityInbox) -> String {
        "sidebar.row.priority.\(inbox.title.lowercased())"
    }

    private func serverSection(_ section: SidebarModel.ServerSection) -> some View {
        let state = sync.state(for: section.id)
        return Section {
            // A row, not a section footer: a macOS sidebar `List` doesn't
            // draw footers at all (seen on macOS 27, #6).
            serverNotes(section, state: state)
            ForEach(section.topics) { topic in
                topicRow(topic)
            }
        } header: {
            serverHeader(section, state: state)
        }
    }

    @ViewBuilder
    private func serverActions(_ section: SidebarModel.ServerSection) -> some View {
        markAllReadButton(.server(section.id), unreadCount: section.unreadCount, identifier: "sidebar.serverMarkRead")
        Button("Subscribe to Topic…", systemImage: "plus.bubble") {
            sheet = .subscribe(serverID: section.id)
        }
        .accessibilityIdentifier("sidebar.serverSubscribe")
        // Only with a sign-in: an anonymous request has no account (#79).
        if section.signsIn {
            Button("Import from Account…", systemImage: "person.crop.circle.badge.plus") {
                sheet = .importTopics(serverID: section.id)
            }
            .accessibilityIdentifier("sidebar.importTopics")
        }
        Button("Remove Server…", systemImage: "trash", role: .destructive) {
            pendingRemoval = .server(id: section.id, host: section.host)
        }
        .accessibilityIdentifier("sidebar.removeServer")
    }

    private func serverHeader(_ section: SidebarModel.ServerSection, state: SyncEngine.ServerState) -> some View {
        HStack(spacing: Spacing.tight) {
            // The host and its dot are one accessibility element on purpose,
            // read as "ntfy.example.com, Live". AppKit merged them anyway,
            // into one element with both identifiers glued together, so the
            // dot was unaddressable on the Mac (#6's live test).
            HStack(spacing: Spacing.tight) {
                // Wraps at the accessibility sizes, so the port needs keeping
                // whole (#134). The label and identifier have the plain host.
                Text(WebOrigin.breakingBeforePort(section.host))
                    .accessibilityLabel(section.host)
                    .font(Typography.serverName)
                    .foregroundStyle(Palette.secondaryText)
                    .textCase(nil)
                    .lineLimit(nameLineLimit)
                connectionIndicator(state)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.serverHeaderLabel(host: section.host, state: state))
            .accessibilityIdentifier("sidebar.server.\(section.host)")
            Spacer(minLength: Spacing.small)
            #if !os(macOS)
            Menu {
                serverActions(section)
            } label: {
                Label("\(section.host) options", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    // The glyph alone was about 22 points square, which the
                    // accessibility audit flags as too small to hit (#17).
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            // The list's tint is the selection's fill (#143), too dark for a
            // glyph on the dark sidebar.
            .tint(.blue)
            .fixedSize()
            .accessibilityIdentifier("sidebar.serverMenu.\(section.host)")
            #endif
        }
        #if os(macOS)
        // Right-click on the Mac. A `Menu` in a macOS sidebar header swallows
        // the whole header: AppKit reports host, dot and button as one
        // `MenuButton`, and a click anywhere on the header opens it (#6).
        .contextMenu {
            serverActions(section)
        }
        #endif
    }

    /// A dot rather than a word, so the header stays one line. The word is in
    /// the header's accessibility label, and a problem's words are in the
    /// notes row.
    @ViewBuilder
    private func connectionIndicator(_ state: SyncEngine.ServerState) -> some View {
        let color: Color? = switch state {
        case .idle: nil
        case .connecting: Palette.tertiaryText
        case .live: .green
        case .reconnecting: .orange
        case .failed: .red
        }
        if let color {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
        }
    }

    nonisolated static func connectionWord(_ state: SyncEngine.ServerState) -> String? {
        switch state {
        case .idle: nil
        case .connecting: "Connecting"
        case .live: "Live"
        case .reconnecting: "Reconnecting"
        case .failed(let problem): problem.title
        }
    }

    /// "Server ntfy.example.com, Live", or without the state while idle.
    ///
    /// "Server" first (#17): a bare host like "ntfy.sh" is what the
    /// accessibility audit calls a label that isn't human-readable, and a
    /// VoiceOver user moving by headings hears what the heading is.
    nonisolated static func serverHeaderLabel(host: String, state: SyncEngine.ServerState) -> String {
        ["Server \(host)", connectionWord(state)].compactMap(\.self).joined(separator: ", ")
    }

    /// What the notes row explains: the server's own problem, or the terms of
    /// service when a topic is waiting for them (#145). ntfy refuses topics
    /// one at a time for it, but it's the account that has to accept, and a
    /// topic's row has only a triangle, which says nothing about how.
    nonisolated static func notedProblem(state: SyncEngine.ServerState, topicProblems: [SyncProblem]) -> SyncProblem? {
        state.problem ?? topicProblems.first { $0 == .termsNotAccepted }
    }

    /// The server's problem and its no-instant-push label, when it has either.
    @ViewBuilder
    private func serverNotes(_ section: SidebarModel.ServerSection, state: SyncEngine.ServerState) -> some View {
        let problem = Self.notedProblem(state: state, topicProblems: section.topics.compactMap { sync.topicProblems[$0.id] })
        if problem != nil || section.lacksInstantPush {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                if let problem {
                    Label {
                        Text("\(problem.title). \(problem.detail)")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .foregroundStyle(Palette.accent)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(problem.title). \(problem.detail)")
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("sidebar.serverProblem")
                }
                if section.lacksInstantPush {
                    Label {
                        // The text is the accessibility element and the
                        // icon is hidden: as a `Label` with its children
                        // ignored, the audit reported the element with no
                        // identifier, so nothing could name it (#17).
                        Text(AddServerView.noInstantPushText)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("sidebar.noInstantPush")
                    } icon: {
                        Image(systemName: "bolt.slash")
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(Palette.tertiaryText)
                }
            }
            .font(Typography.serverStatus)
            .listRowSeparator(.hidden)
            // Information, not a destination.
            .selectionDisabled()
        }
    }

    private func topicRow(_ topic: SidebarModel.TopicRow) -> some View {
        HStack(spacing: Spacing.small) {
            // Not at the accessibility sizes (#17): its letter outgrew the
            // fixed tile and spilled over the name, and the name needs the
            // width more. It's hidden from VoiceOver anyway.
            if !dynamicTypeSize.isAccessibilitySize {
                TopicIconView(monogram: topic.monogram)
            }
            row(
                title: topic.title,
                font: Typography.topicName,
                count: topic.unreadCount,
                isMuted: topic.isMuted,
                retention: topic.retentionOverride,
                problem: sync.topicProblems[topic.id],
                missedMessages: environment.missedMessages.topics.contains(topic.id),
                // The topic rather than the UUID, so a UI test can name the
                // row. Two servers with the same topic would share it, which
                // the fixture never does.
                identifier: "sidebar.topic.\(topic.topic)"
            )
        }
        .accessibilityElement(children: .contain)
        .tag(MessageScope.subscription(topic.id))
        .focusedSelectionBackground()
        .contextMenu {
            markAllReadButton(.scope(.subscription(topic.id)), unreadCount: topic.unreadCount, identifier: "sidebar.markRead")
            Button("Rename…", systemImage: "pencil") {
                sheet = .rename(subscriptionID: topic.id)
            }
            .accessibilityIdentifier("sidebar.rename")
            Picker("Delete Messages After", systemImage: "clock.arrow.circlepath", selection: retentionBinding(topic)) {
                retentionChoices
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("sidebar.deleteAfter")
            muteButton(topic)
            // Only in a build with Apple's entitlement (#15). A runtime check
            // rather than `#if`, so the code behind it always compiles.
            if CriticalAlerts.isEnabledInBuild {
                criticalAlertsToggle(topic)
            }
            Button("Unsubscribe…", systemImage: "minus.circle", role: .destructive) {
                pendingRemoval = .subscription(id: topic.id, title: topic.title)
            }
            .accessibilityIdentifier("sidebar.unsubscribe")
        }
        #if os(iOS)
        .swipeActions(edge: .trailing) {
            Button("Unsubscribe", systemImage: "minus.circle", role: .destructive) {
                pendingRemoval = .subscription(id: topic.id, title: topic.title)
            }
        }
        #endif
    }

    /// Mark All as Read on a topic, a server or an inbox (#62). No
    /// confirmation, unlike Pane 2's: a touch-and-hold or right-click is
    /// already deliberate. No ellipsis, since nothing follows. The bar's
    /// icon, so the two read as the same action. Disabled rather than left
    /// out with nothing unread, as the bar's is, so the menu doesn't change
    /// shape. VoiceOver hears the count from the row.
    private func markAllReadButton(_ target: MarkAllReadTarget, unreadCount: Int, identifier: String) -> some View {
        Button("Mark All as Read", systemImage: "checkmark.circle") {
            Task { await environment.allReadMarker.markAllRead(target) }
        }
        .disabled(unreadCount == 0)
        .accessibilityIdentifier(identifier)
    }

    /// A topic's own retention (#11). "Default" follows Settings, and says
    /// what that is now, so the choice reads without a trip to Settings.
    /// Labelled as ntfy's web app labels it: "Keep Messages: Never" would
    /// read as "keep nothing".
    private func retentionBinding(_ topic: SidebarModel.TopicRow) -> Binding<MessageRetention?> {
        Binding(
            get: { topic.retentionOverride },
            set: { retention in
                Task { await environment.setRetentionOverride(retention, subscriptionID: topic.id) }
            }
        )
    }

    @ViewBuilder
    private var retentionChoices: some View {
        Text("Default (\(environment.settings.messageRetention.title))")
            .tag(MessageRetention?.none)
        ForEach(MessageRetention.allCases) { retention in
            Text(retention.title).tag(MessageRetention?.some(retention))
        }
    }

    // MARK: - Menu bar (#16)

    /// The selected topic's context menu, for the Topic menu. The context
    /// menu is the one thing in the sidebar a keyboard can't open.
    private var selectedTopicActions: TopicActions? {
        guard case .subscription(let id) = selection,
              let section = model.sections.first(where: { $0.topics.contains { $0.id == id } }),
              let topic = section.topics.first(where: { $0.id == id })
        else { return nil }
        return TopicActions(
            title: topic.title,
            host: section.host,
            markAllRead: topic.unreadCount == 0 ? nil : {
                Task { await environment.allReadMarker.markAllRead(.scope(.subscription(topic.id))) }
            },
            rename: { sheet = .rename(subscriptionID: topic.id) },
            retention: retentionBinding(topic),
            defaultRetentionTitle: environment.settings.messageRetention.title,
            isMuted: topic.isMuted,
            toggleMute: { Task { await environment.setMuted(!topic.isMuted, subscriptionID: topic.id) } },
            criticalAlerts: CriticalAlerts.isEnabledInBuild ? criticalAlertsBinding(topic) : nil,
            criticalAlertsDisabled: topic.isMuted,
            unsubscribe: { pendingRemoval = .subscription(id: topic.id, title: topic.title) },
            removeServer: { pendingRemoval = .server(id: section.id, host: section.host) }
        )
    }

    /// Mute and Unmute (#40). Everything behind a mute was built in #12, #15
    /// and #21, but nothing in the app could set it. The icons match the
    /// muted row's `bell.slash`: the item shows what it will do, so Mute
    /// carries the slash. No confirmation: it's undone from the same menu.
    ///
    /// The VoiceOver label also says the state, since an item named for its
    /// action alone leaves "is it muted now?" to inference.
    private func muteButton(_ topic: SidebarModel.TopicRow) -> some View {
        Button(Self.muteTitle(isMuted: topic.isMuted), systemImage: topic.isMuted ? "bell" : "bell.slash") {
            Task { await environment.setMuted(!topic.isMuted, subscriptionID: topic.id) }
        }
        .accessibilityLabel(Self.muteAccessibilityLabel(isMuted: topic.isMuted))
        .accessibilityIdentifier("sidebar.mute")
    }

    /// The item's title, shared with the Mac's Topic menu.
    nonisolated static func muteTitle(isMuted: Bool) -> String {
        isMuted ? "Unmute" : "Mute"
    }

    nonisolated static func muteAccessibilityLabel(isMuted: Bool) -> String {
        isMuted ? "Unmute, topic is muted" : "Mute, topic is not muted"
    }

    /// Per topic and off by default (#15). Turning it on always goes through
    /// a confirmation that says what a critical alert does; turning it off
    /// is immediate. A muted topic can't be critical, so the toggle is
    /// disabled there rather than promising something that won't happen.
    /// The rules are in `docs/notes/13-critical-alerts.md`.
    private func criticalAlertsToggle(_ topic: SidebarModel.TopicRow) -> some View {
        Toggle("Critical Alerts", systemImage: "exclamationmark.triangle", isOn: criticalAlertsBinding(topic))
            .disabled(topic.isMuted)
            .accessibilityIdentifier("sidebar.criticalAlerts")
    }

    private func criticalAlertsBinding(_ topic: SidebarModel.TopicRow) -> Binding<Bool> {
        Binding(
            get: { environment.criticalAlertTopics.contains(topic.id) },
            set: { turnOn in
                if turnOn {
                    pendingCriticalAlerts = topic
                } else {
                    Task { _ = await environment.setCriticalAlerts(false, subscriptionID: topic.id) }
                }
            }
        )
    }

    /// What the confirmation tells the reader before the first critical
    /// alert can reach them (#15). It names the rule (priority 5, or the
    /// publisher's flag) and doesn't oversell: delivery depends on their
    /// server and the network.
    static let criticalAlertsExplanation = "Critical alerts play a sound even when this device is muted or a Focus is on. Only this topic's most urgent messages use them: priority 5, or ones the publisher marks as critical. Delivery depends on your server and network, so don't rely on Pondping as your only alarm. You can turn them off here at any time."

    /// Drawn because a header over blank space reads as a load that failed.
    private func emptyRow(_ state: SidebarEmptyState) -> some View {
        let (title, detail) = switch state {
        case .noServers: ("No servers yet", "Add your ntfy server to start receiving notifications.")
        case .noSubscriptions: ("No subscriptions yet", "Subscribe to a topic to see its notifications here.")
        case .nothingUnread: ("Nothing unread", "Every topic is caught up.")
        }
        return VStack(alignment: .leading, spacing: Spacing.small) {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(title)
                    .font(Typography.topicName)
                    .foregroundStyle(Palette.primaryText)
                Text(detail)
                    .font(Typography.serverStatus)
                    .foregroundStyle(Palette.secondaryText)
            }
            // An explicit label rather than `.combine` alone, which AppKit can
            // report as empty.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title). \(detail)")
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("sidebar.empty")

            switch state {
            case .noServers:
                Button("Add Server…") { sheet = .addServer }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("sidebar.empty.addServer")
            case .noSubscriptions:
                Button("Subscribe to Topic…") { sheet = .subscribe(serverID: nil) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("sidebar.empty.subscribe")
            case .nothingUnread:
                EmptyView()
            }
        }
        .padding(.vertical, Spacing.tight)
        .selectionDisabled()
    }

    /// A title with its unread count, as one accessibility element: "Backups,
    /// 18 unread" rather than "Backups" then a loose "18".
    private func row(
        title: String,
        font: Font,
        count: Int,
        isMuted: Bool = false,
        retention: MessageRetention? = nil,
        problem: SyncProblem? = nil,
        missedMessages: Bool = false,
        icon: (symbol: String, color: Color)? = nil,
        identifier: String
    ) -> some View {
        HStack(spacing: Spacing.small) {
            if let icon {
                // Decorative: the title already says which priority.
                Image(systemName: icon.symbol)
                    .font(font)
                    .foregroundStyle(SidebarRowStyle(color: icon.color))
                    .frame(minWidth: Metrics.faviconSize)
            }
            Text(title)
                .font(font)
                .foregroundStyle(SidebarRowStyle(color: Palette.primaryText))
                .lineLimit(nameLineLimit)
                // Without this the title yields width to the spacer and
                // truncates while there's still room beside the count.
                .layoutPriority(1)
            if isMuted {
                Image(systemName: "bell.slash")
                    .font(.caption)
                    .foregroundStyle(SidebarRowStyle(color: Palette.tertiaryText))
            }
            if retention != nil {
                // The topic's own Delete Messages After (#64), the icon on the
                // menu item that sets it. Shown even when it equals today's
                // default: an override doesn't follow later changes to the
                // default, and that's what the clock warns of. After the bell,
                // as both are settings; the triangle, a problem, ends the run.
                // Decorative: the label says it.
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(SidebarRowStyle(color: Palette.tertiaryText))
                    .accessibilityHidden(true)
            }
            if problem != nil || missedMessages {
                // Messages the server left out (#109): the notice that explains
                // it is in the topic. Or a 403 on this topic alone (#6). The rest of the server
                // syncs, so the header stays green and the row says it.
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(SidebarRowStyle(color: Palette.accent))
            }
            Spacer(minLength: Spacing.small)
            unreadBadge(count)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(title: title, count: count, isMuted: isMuted, retention: retention, problem: problem, missedMessages: missedMessages))
        // A role AppKit knows (#22). An element whose children are ignored
        // has none of its own, and AppKit reported it as `AXUnknown`, which
        // VoiceOver passed over. The outline row around it is what selects.
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(identifier)
    }

    /// In the order the row's icons appear, so what VoiceOver says matches
    /// what's drawn: "Backups, muted, deletes after 1 week, 18 unread" (#64).
    nonisolated static func accessibilityLabel(
        title: String,
        count: Int,
        isMuted: Bool,
        retention: MessageRetention? = nil,
        problem: SyncProblem? = nil,
        missedMessages: Bool = false
    ) -> String {
        var parts = [title]
        if isMuted { parts.append("muted") }
        if let retention { parts.append(retentionPhrase(retention)) }
        if let problem { parts.append(problem.title) }
        if missedMessages { parts.append("older messages missed") }
        if count > 0 { parts.append("\(count) unread") }
        return parts.joined(separator: ", ")
    }

    /// A topic's own retention as part of its row's label (#64). Never is
    /// "never deletes": "deletes after never" reads as a mistake.
    nonisolated static func retentionPhrase(_ retention: MessageRetention) -> String {
        retention == .never ? "never deletes" : "deletes after \(retention.title.lowercased())"
    }

    /// Nothing for zero. A column of "0"s is noise.
    @ViewBuilder
    private func unreadBadge(_ count: Int) -> some View {
        if count > 0 {
            Text(count.formatted())
                .font(Typography.unreadCount)
                .foregroundStyle(SidebarRowStyle(color: Palette.secondaryText))
                .monospacedDigit()
                // Never truncates. The count is the one thing on the row that
                // can't be guessed from context (Pondscroll).
                .fixedSize()
        }
    }
}

private extension View {
    /// Draws `Palette.focusedSelection` over the Mac's own fill for the focused
    /// row (#143), which is the bare accent color. On iOS the list's tint sets it.
    func focusedSelectionBackground() -> some View {
        #if os(macOS)
        listRowBackground(FocusedSelectionBackground())
        #else
        self
        #endif
    }
}

#if os(macOS)
/// The shape and inset of the system's selection, measured on macOS 27. Clear
/// unless the row is the focused selection, so the grey one shows through.
private struct FocusedSelectionBackground: View {
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(backgroundProminence == .increased ? Palette.focusedSelection : .clear)
            .padding(.horizontal, 10)
    }
}
#endif

/// A topic's tile in the sidebar: its monogram on a rounded square.
///
/// ntfy has no per-topic icon. Messages can carry an `icon` URL, but drawing
/// one would mean fetching an arbitrary URL for the sidebar, and #10 owns
/// downloads. #6 decided against a local per-topic emoji: it wasn't in its
/// scope, and the monogram already tells topics apart.
struct TopicIconView: View {
    let monogram: String

    var body: some View {
        Text(monogram)
            .font(Typography.monogram)
            .foregroundStyle(Palette.secondaryText)
            .frame(width: Metrics.faviconSize, height: Metrics.faviconSize)
            .background(Palette.selection, in: .rect(cornerRadius: Metrics.cornerRadius))
            .accessibilityHidden(true)
    }
}
