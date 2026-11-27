//
//  MessageListView.swift
//  Pondping
//

import SwiftUI

/// Pane 2, the message list for the selected scope.
///
/// **A stand-in until #7.** #5 needs the detail column to exist, to show which
/// scope is selected, and to own the Unread/All filter so `ReadingSession` has
/// something to restore. #7 replaces the body with the real list and keeps the
/// signature, so `RootView` doesn't change.
struct MessageListView: View {

    @Environment(AppEnvironment.self) private var environment
    let scope: MessageScope
    @Binding var readFilter: ReadFilter

    private var title: String {
        switch scope {
        case .all: "Unread"
        case .subscription(let id): environment.sidebar.topic(id: id)?.title ?? "Topic"
        }
    }

    private var unreadCount: Int {
        switch scope {
        case .all: environment.sidebar.totalUnread
        case .subscription(let id): environment.sidebar.topic(id: id)?.unreadCount ?? 0
        }
    }

    private var subtitle: String {
        unreadCount == 1 ? "1 unread" : "\(unreadCount) unread"
    }

    var body: some View {
        // Plain `Text`s rather than `ContentUnavailableView`, which merges its
        // label and description into one element and drops the identifiers
        // the UI tests look for. Labelled explicitly, because AppKit reports an
        // empty label for a `Text` carrying only an identifier.
        VStack(spacing: Spacing.small) {
            Text(title)
                .font(ListTypography.default.listTitle)
                .foregroundStyle(Palette.primaryText)
                .accessibilityLabel(title)
                .accessibilityIdentifier("messages.title")
            Text(subtitle)
                .font(ListTypography.default.listSubtitle)
                .foregroundStyle(Palette.secondaryText)
                .accessibilityLabel(subtitle)
                .accessibilityIdentifier("messages.subtitle")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("messages.root")
        .background(Palette.background)
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("Show", selection: $readFilter) {
                    Text("Unread").tag(ReadFilter.unread)
                    Text("All").tag(ReadFilter.all)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("messages.filter")
            }
        }
    }
}
