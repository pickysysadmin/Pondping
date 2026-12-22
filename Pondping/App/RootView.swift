//
//  RootView.swift
//  Pondping
//

import os
import SwiftUI

/// The adaptive shell (#5): Pane 1 (subscriptions) in the sidebar and Pane 2
/// (messages) in the detail column. Adapted from Pondscroll's `RootView`.
///
/// One code path for all three platforms. `NavigationSplitView` collapses to a
/// stack on iPhone by itself, so there's no `horizontalSizeClass` branch.
struct RootView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase

    /// Nil at launch, deliberately (Pondscroll). A collapsed split view shows
    /// whichever column the selection points at, so launching with `.all`
    /// selected opened the iPhone straight into Pane 2 with Pane 1 one back-tap
    /// away. `preferredCompactColumn` doesn't override it; the selection wins.
    /// With nil, the iPhone starts on Pane 1 and the iPad and Mac detail column
    /// falls back to Unread below, so it isn't empty either.
    @State private var selection: MessageScope?
    /// Both columns, explicitly. Left to the default, an iPad in portrait
    /// starts with the sidebar tucked away and the app opens on a bare list.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    /// Pane 1 is the root of the collapsed stack. Belt and braces alongside
    /// the nil launch selection, which alone wasn't enough in Pondscroll.
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var sheet: RootSheet?
    /// The detail column's stack: at most the open message (#7). Owned here
    /// so a scope change can pop it, and watched by Pane 2 for its sticky
    /// message.
    @State private var path: [MessageID] = []
    /// The scope a restore is assigning, consumed by the `onChange` it
    /// triggers (Pondscroll). That `onChange` empties `path`, which would
    /// undo the restore's own push. `onChange` runs on the next update, not at
    /// the assignment, so a token the handler consumes is right whenever it
    /// runs, where a flag cleared on return might be cleared too early.
    @State private var restoringScope: MessageScope?
    /// The message a restore wants open, handed to Pane 2 to push. Assigning
    /// `path` at launch is unreliable: the `MessageID` destination is declared
    /// inside `MessageListView`, which a collapsed split view doesn't build
    /// until the selection points at it, and a path element with no
    /// destination is dropped silently (Pondscroll).
    @State private var pendingMessageID: MessageID?
    /// The deep link last acted on. A notification tap that launched the app
    /// arrives before the sidebar has loaded, when it can't be acted on yet,
    /// so the launch task looks again; this stops it acting twice (#13).
    @State private var handledOpenToken: Int?
    /// The topic link last acted on (#14), for the same reason.
    @State private var handledLinkToken: Int?

    var body: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility,
            preferredCompactColumn: $compactColumn
        ) {
            SubscriptionSidebarView(
                selection: $selection,
                sheet: $sheet
            )
            // As wide as it goes at the accessibility sizes (#17). At AX5 an
            // iPad's 280-point sidebar cut every name to a few letters.
            .navigationSplitViewColumnWidth(
                min: Metrics.sidebarMinWidth,
                ideal: dynamicTypeSize.isAccessibilitySize ? Metrics.sidebarMaxWidth : Metrics.sidebarIdealWidth,
                max: Metrics.sidebarMaxWidth
            )
        } detail: {
            NavigationStack(path: $path) {
                MessageListView(
                    scope: selection ?? .all,
                    path: $path,
                    pendingMessageID: $pendingMessageID
                )
            }
            #if os(macOS)
            // Narrower and the list's rows squeeze their headlines to a word
            // (#16). The sidebar has its own minimum above.
            .frame(minWidth: Metrics.messageColumnMinWidth)
            #endif
        }
        .navigationSplitViewStyle(.balanced)
        .focusedSceneValue(\.windowActions, windowActions)
        // j and k, and the arrows where the focused view doesn't take them
        // itself (the sidebar's table moves between topics), go between
        // messages (#16). A text field takes the letters first. Anything
        // with a modifier is left alone, for the menu's shortcuts.
        .onKeyPress(keys: [.downArrow, .upArrow, "j", "k"], phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            let offset = (press.key == .downArrow || press.key == "j") ? 1 : -1
            return openAdjacent(offset) ? .handled : .ignored
        }
        // Written as they change, because a cold launch is the only time
        // they're read back (see `ReadingSession`).
        .onChange(of: selection) { _, selection in
            // A restore's own assignment: let it through without popping.
            if let restoringScope, restoringScope == selection {
                self.restoringScope = nil
                return
            }
            // Otherwise the detail would go on showing a message from the
            // old scope.
            if !path.isEmpty { RoutingLog.logger.notice("root: scope change pops \(path.count)") }
            path.removeAll()
            environment.readingSession.setScope(selection)
        }
        // Written from `path` so every route in and out counts: a row tap,
        // swipe-back, a restore, a scope change, and a sync deleting the
        // open message.
        .onChange(of: path) { _, path in
            environment.readingSession.setOpenMessageID(path.last)
        }
        // Every read-state change reloads the sidebar, so its total is the
        // signal for the Dock and Home Screen badge (#16), the Mac's menu bar
        // extra (#21), and for sending the reads to the server (#28).
        // Separate tasks, so a slow server never holds up the badge.
        .onChange(of: environment.sidebar.totalUnread) {
            Task { await environment.refreshBadge() }
            Task { await environment.refreshMenuBar() }
            Task { await environment.readSync.send() }
        }
        .onChange(of: environment.openRequest) { _, request in
            if let request { handleOpen(request) }
        }
        // `ntfy://` links (#14), registered in `Pondping-Info.plist`.
        .onOpenURL { url in environment.openLink(url) }
        .onChange(of: environment.linkRequest) { _, request in
            if let request { Task { await handleLink(request) } }
        }
        .sheet(item: $sheet) { sheet in
            sheetContent(sheet)
                // Repeated from `PondpingApp` on purpose (Pondscroll):
                // `preferredColorScheme` is a preference that travels up to its
                // host, and a sheet is hosted apart from the window. Without this
                // the app behind Settings changed theme and the sheet didn't (#9).
                .preferredColorScheme(environment.settings.theme.colorScheme)
        }
        // A first launch from a topic link adds its server without the welcome,
        // so the permission prompt comes here instead (#110). Once the sheet
        // has closed, so it doesn't cover the Subscribe step. Watching both
        // also catches an add that finishes after its sheet was closed.
        .onChange(of: sheet == nil && environment.hasServerBeforeWelcome) { _, isDue in
            if isDue { Task { await environment.finishWelcome() } }
        }
        // An unsubscribed or removed topic mustn't stay selected, or Pane 2
        // would go on showing a topic that isn't there (#6).
        .onChange(of: environment.sidebar.sections) {
            if let selection, !environment.sidebar.contains(selection) {
                self.selection = Self.fallback(from: selection)
            }
        }
        // Turning an inbox on or off changes the rows and their counts, and
        // turning off the one being read returns the reader to Unread (#41).
        .onChange(of: environment.settings.priorityInboxes) {
            if let selection, !environment.sidebar.contains(selection) {
                self.selection = Self.fallback(from: selection)
            }
            Task { await environment.sidebar.load() }
        }
        .onChange(of: environment.settings.priorityInboxesIncludeMuted) {
            Task {
                await environment.sidebar.load()
                await environment.messageList.load()
            }
        }
        // Live streams only while the app is in front (#6). In the
        // background iOS suspends the sockets anyway; background refresh and
        // push are #13 and #12. `.inactive` (Control Centre, the app
        // switcher, a Mac window losing focus) keeps them: it's brief, and
        // reconnecting after every glance would poll the server each time.
        //
        // Retention (#11) prunes on the way back in, at most hourly, and asks
        // for a background prune on the way out.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                Task {
                    // What the extension stored while the app was suspended
                    // (#12), before the stream's catch-up.
                    await environment.didBecomeActive()
                    await environment.pruner.pruneIfDue()
                    await environment.sync.startLive()
                    // Deletes queued before a quit or while offline (#42).
                    // After the streams open, so a server's deletes wait for
                    // its catch-up, which may bring an update that cancels
                    // one (#99).
                    await environment.deleteSync.send()
                }
                // Reads queued while offline, or before a quit (#28).
                Task { await environment.readSync.send() }
            case .background:
                // Closes the undo window (#42): a suspended app can be ended
                // without notice, and its files would wait for a relaunch.
                environment.deleter.commit()
                environment.sync.stopLive()
                environment.pruner.scheduleBackgroundPrune()
                if !environment.isUITesting { environment.backgroundRefresh.schedule() }
            default: break
            }
        }
        .task {
            // The fixture, then the sidebar, once per launch (#21). A Mac
            // window reopened after ⌘W finds it done.
            await environment.prepareStore()
            // A link that launched the app (#14), before the restore, so a
            // topic it opens is what the restore below finds requested.
            if let request = environment.linkRequest {
                await handleLink(request)
            }
            // After the load, because a restored topic has to be checked
            // against what's in the store. A notification tap that launched
            // the app wins over the restore (#13).
            if let request = environment.openRequest {
                RoutingLog.logger.notice("root: launch found open \(request.token)")
                handleOpen(request)
            } else {
                RoutingLog.logger.notice("root: launch restores the session")
                await restoreSession()
            }
            if environment.shouldShowWelcome, sheet == nil {
                sheet = .welcome
            }
            // The prune, the schedulers, attachments and push (#21). The
            // Mac's `AppDelegate` has usually started them already, because
            // a login launch has no window to start them from.
            await environment.startServices()
            if scenePhase == .active {
                await environment.sync.startLive()
            }
        }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: RootSheet) -> some View {
        switch sheet {
        case .settings: SettingsSheet()
        case .addServer: AddServerView()
        case .subscribe(let serverID):
            SubscribeView(initialServerID: serverID, addServerForLink: { self.sheet = .link($0, serverID: nil) })
        case .link(let link, let serverID?):
            SubscribeView(initialServerID: serverID, link: link, addServerForLink: { self.sheet = .link($0, serverID: nil) })
        case .link(let link, nil):
            AddServerView(link: link)
        case .rename(let subscriptionID): RenameTopicView(subscriptionID: subscriptionID)
        case .importTopics(let serverID): ImportTopicsView(serverID: serverID)
        case .welcome:
            WelcomeView { addsServer in
                Task {
                    await environment.finishWelcome()
                    // Swapping the item dismisses the welcome and presents
                    // Add Server in its place.
                    self.sheet = addsServer ? .addServer : nil
                }
            }
        }
    }

    // MARK: - Keyboard and menu (#16)

    private var windowActions: WindowActions {
        WindowActions(
            subscribe: environment.sidebar.serverCount == 0 ? nil : { sheet = .subscribe(serverID: nil) },
            addServer: { sheet = .addServer },
            goBack: path.isEmpty ? nil : { path.removeLast() },
            nextMessage: { _ = openAdjacent(1) },
            previousMessage: { _ = openAdjacent(-1) }
        )
    }

    /// Opens the message below (1) or above (-1) the open one, or the first
    /// on screen when none is (`MessageListModel.adjacentMessage`). Replaces
    /// the open message rather than pushing, so Back still returns to the
    /// list.
    ///
    /// Past the last loaded row, it fetches the next page first (#23), so
    /// the keyboard carries on into older messages.
    private func openAdjacent(_ offset: Int) -> Bool {
        guard sheet == nil else { return false }
        let list = environment.messageList
        if list.adjacentNeedsOlderPage(to: path.last, offset: offset) {
            let anchor = path.last
            Task {
                await list.loadOlder()
                if let id = list.adjacentMessage(to: anchor, offset: offset) { path = [id] }
            }
            return true
        }
        guard let id = list.adjacentMessage(to: path.last, offset: offset) else { return false }
        path = [id]
        return true
    }

    /// A deep link (#8, #13): select the topic, have Pane 2 land on the
    /// message, and open it. Routed through `restoringScope` and
    /// `pendingMessageID` like a restore, because a plain selection change
    /// empties `path` on an update that can come after Pane 2 has pushed.
    /// The scope is written to the session by hand, which a restore skips.
    ///
    /// Without a message (#13), it's a plain selection change, which pops
    /// whatever message was open.
    private func handleOpen(_ request: OpenMessageRequest) {
        guard request.token != handledOpenToken else {
            RoutingLog.logger.notice("root: open \(request.token) already handled")
            return
        }
        let scope = MessageScope.subscription(request.subscriptionID)
        guard environment.sidebar.contains(scope) else {
            RoutingLog.logger.notice("root: open \(request.token) waits, topic not in sidebar (loaded \(environment.sidebar.hasLoaded))")
            return
        }
        handledOpenToken = request.token
        guard let id = request.messageID else {
            RoutingLog.logger.notice("root: open \(request.token) has no message, topic only")
            if selection == scope { path.removeAll() } else { selection = scope }
            return
        }
        RoutingLog.logger.notice("root: open \(request.token) on a message, same topic \(selection == scope), path \(path.count)")
        environment.messageList.land(on: id)
        if selection != scope {
            restoringScope = scope
            selection = scope
            environment.readingSession.setScope(scope)
        }
        pendingMessageID = id
    }

    /// A topic link (#14): open the topic if it's subscribed, or show the
    /// sheet that subscribes to it, filled in (`LinkDestination`). It
    /// replaces whatever sheet is up, the welcome included: the reader opened
    /// the link to get to the topic. The welcome comes back at the next launch
    /// unless the link added a server, which finishes it (#110).
    private func handleLink(_ request: LinkRequest) async {
        guard request.token != handledLinkToken else { return }
        handledLinkToken = request.token
        let servers = (try? await environment.store.servers()) ?? []
        let subscriptions = (try? await environment.store.subscriptions()) ?? []
        switch LinkDestination.resolve(request.link, servers: servers, subscriptions: subscriptions) {
        case .topic(let subscriptionID):
            sheet = nil
            environment.open(subscription: subscriptionID)
        case .subscribe(let serverID):
            sheet = .link(request.link, serverID: serverID)
        case .addServer:
            sheet = .link(request.link, serverID: nil)
        }
    }

    /// Where to go when `scope` stops naming a row. A priority inbox turned
    /// off falls back to Unread, which holds every message it did (#41). A
    /// topic that's gone falls back to the launch state (#6): on a phone,
    /// Pane 1 rather than a list pushed for a topic the reader didn't pick.
    static func fallback(from scope: MessageScope) -> MessageScope? {
        switch scope {
        case .priority: .all
        case .all, .subscription: nil
        }
    }

    /// Puts back the scope and the open message the app was last showing.
    /// Pane 2's filter is restored by `MessageListModel` itself.
    ///
    /// A subscription deleted since (#6) is forgotten rather than restored,
    /// because selecting it would point Pane 2 at a topic that isn't there.
    /// A message deleted or pruned since is forgotten for the same reason.
    private func restoreSession() async {
        let session = environment.readingSession.load()
        // No scope means the launch state, where a phone shows Pane 1 with
        // nothing pushed. A message left waiting there would be pushed onto
        // whichever topic the reader picks next, so it isn't restored.
        guard var scope = session.scope else { return }
        if !environment.sidebar.contains(scope) {
            // A priority inbox turned off since is still a place to read
            // from: Unread, which held all its messages (#41).
            guard let fallback = Self.fallback(from: scope) else {
                environment.readingSession.setScope(nil)
                environment.readingSession.setOpenMessageID(nil)
                return
            }
            scope = fallback
            environment.readingSession.setScope(scope)
        }
        restoringScope = scope
        selection = scope
        guard let id = session.openMessageID else { return }
        RoutingLog.logger.notice("root: restore wants a message open")
        guard (try? await environment.store.message(id: id)) != nil else {
            environment.readingSession.setOpenMessageID(nil)
            return
        }
        pendingMessageID = id
    }
}

/// What the one sheet slot can show. One slot rather than several `.sheet`
/// modifiers, because stacking those on one view is unreliable (#5).
enum RootSheet: Identifiable, Hashable {
    case settings
    case addServer
    /// Subscribe, with a server preselected when opened from its section.
    case subscribe(serverID: UUID?)
    case rename(subscriptionID: UUID)
    /// The topics saved in a server's ntfy account (#79).
    case importTopics(serverID: UUID)
    /// The first launch's welcome (#13).
    case welcome
    /// A topic link (#14): Subscribe on the server it names, or Add Server
    /// first when that server isn't added (nil).
    case link(NtfyLink, serverID: UUID?)

    var id: String {
        switch self {
        case .welcome: "welcome"
        case .settings: "settings"
        case .addServer: "addServer"
        case .subscribe(let id): "subscribe.\(id?.uuidString ?? "")"
        case .rename(let id): "rename.\(id.uuidString)"
        case .importTopics(let id): "importTopics.\(id.uuidString)"
        case .link(let link, let serverID): "link.\(link.id).\(serverID?.uuidString ?? "")"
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
