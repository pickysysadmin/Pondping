//
//  SubscriptionSidebarView.swift
//  Pondping
//

import SwiftUI

/// Pane 1: the subscription sidebar (#5). Adapted from Pondscroll's
/// `FeedSidebarView`.
///
/// Top to bottom: a title block with the server summary, the big **Unread**
/// row, then one section per server with its topics. Nothing here reads a
/// `ModelContext`. The rows and every count come from `SidebarModel`.
struct SubscriptionSidebarView: View {

    @Environment(AppEnvironment.self) private var environment
    @Binding var selection: MessageScope?
    /// The gear, on iOS and iPadOS only. macOS reaches Settings through its
    /// own scene on ⌘,, as in Pondscroll: there `placement: .navigation` lands
    /// the gear in the window toolbar beside Pane 2's title rather than over
    /// the sidebar.
    @Binding var isShowingSettings: Bool

    private var model: SidebarModel { environment.sidebar }
    private var preferences: SidebarPreferences { environment.sidebarPreferences }

    private var visibleSections: [SidebarModel.ServerSection] {
        model.visibleSections(
            sort: preferences.sort,
            hidingRead: preferences.hidesRead,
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
        // No custom list background: the system sidebar material is Liquid
        // Glass, and painting over it would opt the chrome out.
        .accessibilityIdentifier("sidebar.root")
        .navigationTitle(AppInfo.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if !os(macOS)
            ToolbarItem(placement: .navigation) {
                Button {
                    isShowingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("sidebar.settings")
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                optionsMenu
            }
        }
    }

    // MARK: - Options

    /// Sort and hide-read in one menu, the way Mail and Reminders offer view
    /// options, rather than two toolbar buttons competing with the gear.
    private var optionsMenu: some View {
        @Bindable var preferences = environment.sidebarPreferences
        return Menu {
            Picker("Sort By", selection: $preferences.sort) {
                ForEach(SidebarSort.allCases) { sort in
                    Text(sort.displayName).tag(sort)
                }
            }
            .accessibilityIdentifier("sidebar.sort")
            Toggle("Hide Read Topics", isOn: $preferences.hidesRead)
                .accessibilityIdentifier("sidebar.hideRead")
        } label: {
            Label("View Options", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("sidebar.options")
    }

    // MARK: - Header

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(AppInfo.name)
                    .font(Typography.appTitle)
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    // Labelled explicitly: AppKit reports an empty label for a
                    // `Text` that carries only an identifier.
                    .accessibilityLabel(AppInfo.name)
                    .accessibilityIdentifier("sidebar.title")

                Text(serverStatus)
                    .font(Typography.serverStatus)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityLabel(serverStatus)
                    .accessibilityIdentifier("sidebar.serverStatus")

                // Shown, not swallowed: an in-memory store that vanishes at quit
                // would otherwise look like a sync bug forever (#4).
                if let failure = environment.startupFailure ?? model.loadFailure {
                    banner(failure)
                }
            }
            .padding(.vertical, Spacing.small)
            .listRowSeparator(.hidden)
            // A title block, not a destination.
            .selectionDisabled()
        }
    }

    /// The server half of Pondscroll's "host and last sync" line. #6 adds the
    /// connection state per server.
    private var serverStatus: String {
        switch model.serverCount {
        case 0: "No servers"
        case 1: "1 server"
        default: "\(model.serverCount) servers"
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
        }
    }

    private func serverSection(_ section: SidebarModel.ServerSection) -> some View {
        Section {
            ForEach(section.topics) { topic in
                topicRow(topic)
            }
        } header: {
            Text(section.host)
                .font(Typography.serverName)
                .foregroundStyle(Palette.secondaryText)
                .textCase(nil)
                .accessibilityIdentifier("sidebar.server.\(section.id.uuidString)")
        }
    }

    private func topicRow(_ topic: SidebarModel.TopicRow) -> some View {
        HStack(spacing: Spacing.small) {
            TopicIconView(monogram: topic.monogram)
            row(
                title: topic.title,
                font: Typography.topicName,
                count: topic.unreadCount,
                isMuted: topic.isMuted,
                // The topic rather than the UUID, so a UI test can name the
                // row. Two servers with the same topic would share it, which
                // the fixture never does.
                identifier: "sidebar.topic.\(topic.topic)"
            )
        }
        .accessibilityElement(children: .contain)
        .tag(MessageScope.subscription(topic.id))
    }

    /// Drawn because a header over blank space reads as a load that failed.
    private func emptyRow(_ state: SidebarEmptyState) -> some View {
        let (title, detail) = switch state {
        case .noServers: ("No servers yet", "Add your ntfy server to start receiving notifications.")
        case .noSubscriptions: ("No subscriptions yet", "Subscribe to a topic to see its notifications here.")
        case .nothingUnread: ("Nothing unread", "Every topic is caught up.")
        }
        return VStack(alignment: .leading, spacing: Spacing.tight) {
            Text(title)
                .font(Typography.topicName)
                .foregroundStyle(Palette.primaryText)
            Text(detail)
                .font(Typography.serverStatus)
                .foregroundStyle(Palette.secondaryText)
        }
        .padding(.vertical, Spacing.tight)
        // An explicit label rather than `.combine` alone, which AppKit can
        // report as empty.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityIdentifier("sidebar.empty")
        .selectionDisabled()
    }

    /// A title with its unread count, as one accessibility element: "Backups,
    /// 18 unread" rather than "Backups" then a loose "18".
    private func row(
        title: String,
        font: Font,
        count: Int,
        isMuted: Bool = false,
        identifier: String
    ) -> some View {
        HStack(spacing: Spacing.small) {
            Text(title)
                .font(font)
                .foregroundStyle(Palette.primaryText)
                .lineLimit(1)
                // Without this the title yields width to the spacer and
                // truncates while there's still room beside the count.
                .layoutPriority(1)
            if isMuted {
                Image(systemName: "bell.slash")
                    .font(.caption)
                    .foregroundStyle(Palette.tertiaryText)
            }
            Spacer(minLength: Spacing.small)
            unreadBadge(count)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(title: title, count: count, isMuted: isMuted))
        .accessibilityIdentifier(identifier)
    }

    nonisolated static func accessibilityLabel(title: String, count: Int, isMuted: Bool) -> String {
        var parts = [title]
        if isMuted { parts.append("muted") }
        if count > 0 { parts.append("\(count) unread") }
        return parts.joined(separator: ", ")
    }

    /// Nothing for zero. A column of "0"s is noise.
    @ViewBuilder
    private func unreadBadge(_ count: Int) -> some View {
        if count > 0 {
            Text(count.formatted())
                .font(Typography.unreadCount)
                .foregroundStyle(Palette.secondaryText)
                .monospacedDigit()
                // Never truncates. The count is the one thing on the row that
                // can't be guessed from context (Pondscroll).
                .fixedSize()
        }
    }
}

/// A topic's tile in the sidebar: its monogram on a rounded square.
///
/// ntfy has no per-topic icon. Messages can carry an `icon` URL, but drawing
/// one would mean fetching an arbitrary URL for the sidebar, and #10 owns
/// downloads. #6 decides whether a topic gets an emoji of its own.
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
