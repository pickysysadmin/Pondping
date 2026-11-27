//
//  RootView.swift
//  Pondping
//

import SwiftUI

/// The adaptive shell (#5): Pane 1 (subscriptions) in the sidebar and Pane 2
/// (messages) in the detail column. Adapted from Pondscroll's `RootView`.
///
/// One code path for all three platforms. `NavigationSplitView` collapses to a
/// stack on iPhone by itself, so there's no `horizontalSizeClass` branch.
struct RootView: View {

    @Environment(AppEnvironment.self) private var environment

    /// Nil at launch, deliberately (Pondscroll). A collapsed split view shows
    /// whichever column the selection points at, so launching with `.all`
    /// selected opened the iPhone straight into Pane 2 with Pane 1 one back-tap
    /// away. `preferredCompactColumn` doesn't override it; the selection wins.
    /// With nil, the iPhone starts on Pane 1 and the iPad and Mac detail column
    /// falls back to Unread below, so it isn't empty either.
    @State private var selection: MessageScope?
    /// Both columns, explicitly. Left to the default, an iPad in portrait
    /// starts with the sidebar tucked away and the app opens on a bare list.
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    /// Pane 1 is the root of the collapsed stack. Belt and braces alongside
    /// the nil launch selection, which alone wasn't enough in Pondscroll.
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var readFilter = ReadFilter.unread
    @State private var sheet: Sheet?

    /// One sheet slot rather than several `.sheet` modifiers, because stacking
    /// those on one view is unreliable. #6 adds the add-server and subscribe
    /// cases here.
    private enum Sheet: String, Identifiable {
        case settings
        var id: String { rawValue }
    }

    var body: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility,
            preferredCompactColumn: $compactColumn
        ) {
            SubscriptionSidebarView(
                selection: $selection,
                isShowingSettings: Binding(
                    get: { sheet == .settings },
                    set: { sheet = $0 ? .settings : nil }
                )
            )
            .navigationSplitViewColumnWidth(
                min: Metrics.sidebarMinWidth,
                ideal: Metrics.sidebarIdealWidth,
                max: Metrics.sidebarMaxWidth
            )
        } detail: {
            // The stack is here now so #7's message detail can push onto it.
            // When #7 adds a path, it also needs Pondscroll's `restoringScope`
            // token: a scope change pops the path, and the restore's own
            // assignment must not pop what the restore just pushed.
            NavigationStack {
                MessageListView(scope: selection ?? .all, readFilter: $readFilter)
            }
        }
        .navigationSplitViewStyle(.balanced)
        // Written as they change, because a cold launch is the only time
        // they're read back (see `ReadingSession`).
        .onChange(of: selection) { _, selection in
            environment.readingSession.setScope(selection)
        }
        .onChange(of: readFilter) { _, readFilter in
            environment.readingSession.setReadFilter(readFilter)
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .settings: SettingsSheet()
            }
        }
        .task {
            // Before the store is read: the fixture *is* the store for a
            // seeded UI-test run, and a no-op for every other launch.
            await environment.seedUITestFixtureIfRequested()
            await environment.sidebar.load()
            // After the load, because a restored topic has to be checked
            // against what's in the store.
            restoreSession()
        }
    }

    /// Puts back the scope and filter the app was last showing.
    ///
    /// A subscription deleted since (#6) is forgotten rather than restored,
    /// because selecting it would point Pane 2 at a topic that isn't there.
    private func restoreSession() {
        let session = environment.readingSession.load()
        if let filter = session.readFilter {
            readFilter = filter
        }
        guard let scope = session.scope else { return }
        if environment.sidebar.contains(scope) {
            selection = scope
        } else {
            environment.readingSession.setScope(nil)
        }
    }
}

/// Values the app shows about itself.
enum AppInfo {
    static let name = "Pondping"
}

#Preview {
    RootView()
        .environment(AppEnvironment(location: .inMemory))
}
