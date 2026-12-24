//
//  MessageDetailView.swift
//  Pondping
//

import os
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One message in full (#7): its header, the body (markdown when the
/// publisher sent `text/markdown`), the click URL, action buttons, and the
/// attachment, kept on the device after the server's copy expires (#10).
///
/// Opening it marks the message read. The list keeps it visible as the sticky
/// message, so the reader can mark it unread again on the way back.
struct MessageDetailView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The window's, so ⌘Z undoes a delete on the Mac (#42).
    @Environment(\.undoManager) private var undoManager

    let messageID: MessageID
    @Binding var path: [MessageID]

    @State private var message: MessageSnapshot?
    @State private var blocks: [MarkdownBlock] = []
    @State private var hasLoaded = false
    @State private var pendingHTTPAction: NtfyAction?
    @State private var actionStatus: String?
    /// Where Space pages to (#16).
    @State private var scrollPosition = ScrollPosition(edge: .top)
    /// The scroll's latest geometry. A box rather than state, because it
    /// changes on every scroll tick and nothing is drawn from it.
    @State private var scrollGeometry = ScrollGeometryBox()
    /// Focus on the page, so j, k, the arrows and Space reach it on the Mac
    /// without a click first (#16).
    @FocusState private var isFocused: Bool

    /// The body's size and family (#9), apart from the list's, times
    /// Dynamic Type.
    private var typography: ListTypography {
        var typography = environment.settings.bodyTypography
        typography.dynamicTypeSize = dynamicTypeSize
        return typography
    }

    var body: some View {
        ScrollView {
            if let message {
                content(message)
                    .padding(.horizontal, Spacing.large)
                    .padding(.vertical, Spacing.section)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
            } else if hasLoaded {
                Text("This message is no longer stored.")
                    .foregroundStyle(Palette.secondaryText)
                    .padding(Spacing.section)
            }
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { _, geometry in
            scrollGeometry.latest = geometry
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.space, phases: [.down, .repeat]) { press in
            page(down: !press.modifiers.contains(.shift))
            return .handled
        }
        // Plain ⌫ deletes the open message (#42), as in Mail. Here rather
        // than as the menu item's key equivalent, which would fire before the
        // search field's own ⌫ and delete a message instead of a character.
        // This view only has it while it has focus. Not on a repeat, so a
        // held key deletes one message.
        .onKeyPress(.delete, phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
                  let message
            else { return .ignored }
            Task { await delete(message) }
            return .handled
        }
        .focusedSceneValue(\.messageActions, message.map(actions(for:)))
        .background(Palette.background)
        .accessibilityIdentifier("detail.root")
        .navigationTitle(message.map { topicTitle(for: $0) } ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbar }
        .task(id: messageID) {
            isFocused = true
            await load(markingRead: true)
        }
        // Every sync write and read-state change reloads the list, and this
        // reloads with it. A `message_delete` for the open message (#6) then
        // finds nothing, and the detail closes itself.
        .onChange(of: environment.messageList.revision) {
            Task { await load(markingRead: false) }
        }
        .confirmationDialog(
            pendingHTTPAction.map(Self.confirmation) ?? "",
            isPresented: Binding(
                get: { pendingHTTPAction != nil },
                set: { if !$0 { pendingHTTPAction = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingHTTPAction
        ) { action in
            Button("Send Request") {
                Task { await send(action) }
            }
            .accessibilityIdentifier("detail.action.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { action in
            // Below the host, never above it: as the title, a label with line
            // breaks or a long one pushed the host out of the dialog and left
            // Send Request in view. At the largest text size a cleaned one
            // still did (#115).
            Text(action.label.text)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ message: MessageSnapshot) -> some View {
        let tags = EmojiTags.split(message.tags)
        VStack(alignment: .leading, spacing: Spacing.large) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    Text(topicTitle(for: message).localizedUppercase)
                        .font(typography.messageSource)
                        .foregroundStyle(Palette.secondaryText)
                    PriorityBadge(priority: message.priority, font: typography.messageTag)
                    Spacer(minLength: Spacing.small)
                    Text(message.time, format: .dateTime.weekday().month().day().hour().minute())
                        .font(typography.messageTime)
                        .foregroundStyle(Palette.secondaryText)
                }
                if let title = MessageRow.title(of: message, tags: tags) {
                    Text(title)
                        .font(typography.detailTitle)
                        .foregroundStyle(Palette.primaryText)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("detail.title")
                } else if !tags.emoji.isEmpty {
                    // No title to put them in front of, so they lead the body.
                    Text(tags.emoji).font(typography.detailTitle)
                }
                if !tags.words.isEmpty {
                    Text(tags.words.joined(separator: " · "))
                        .font(typography.messageTag)
                        .foregroundStyle(Palette.tertiaryText)
                }
            }

            bodyView(message)
                .accessibilityIdentifier("detail.body")

            if let click = message.click.flatMap(URL.init(string:)) {
                linkButton(click)
            }

            let actions = message.actions.filter(\.isShown)
            if !actions.isEmpty {
                actionButtons(actions)
            }

            if let attachment = message.attachment {
                AttachmentSection(message: message, attachment: attachment, typography: typography)
            }
        }
        // On the container, so every `Text` below can be selected and copied
        // (ntfy-ios PR 60). Selection stays within one block; see
        // `MarkdownView`.
        .textSelection(.enabled)
        .tint(Palette.accent)
    }

    @ViewBuilder
    private func bodyView(_ message: MessageSnapshot) -> some View {
        if message.isMarkdown, environment.settings.rendersMarkdown {
            MarkdownView(blocks: blocks, typography: typography)
        } else {
            // One paragraph, unless the body has columns to line up (#31).
            MarkdownView(blocks: AlignedText.plainBlocks(message.body), typography: typography)
        }
    }

    private func linkButton(_ url: URL) -> some View {
        Button {
            openURL(url) // tap-rule: a button
        } label: {
            Label(url.shownDestination ?? url.absoluteString, systemImage: "arrow.up.right.square")
                .lineLimit(1)
                // Keeps the end, which says whose host it is (#121).
                .truncationMode(.middle)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Open link, \(url.shownDestination ?? url.absoluteString)")
        .accessibilityIdentifier("detail.click")
    }

    private func actionButtons(_ actions: [NtfyAction]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            FlowingButtons(actions: actions) { action in
                perform(action)
            }
            if let actionStatus {
                Text(actionStatus)
                    .font(typography.messageTag)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("detail.action.status")
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let message {
                TypographyButton(target: .body, identifier: "detail.typography")

                Button {
                    Clipboard.copy(Self.copyText(for: message))
                } label: {
                    Label("Copy Message", systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("detail.copy")

                Button {
                    Task { await toggleRead(message) }
                } label: {
                    Label(message.isRead ? "Mark as Unread" : "Mark as Read",
                          systemImage: message.isRead ? "checkmark.circle.fill" : "circle")
                }
                .accessibilityIdentifier("detail.toggleRead")

                Button(role: .destructive) {
                    Task { await delete(message) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .accessibilityIdentifier("detail.delete")
            }
        }
    }

    // MARK: - Keyboard and menu (#16)

    private func actions(for message: MessageSnapshot) -> MessageActions {
        MessageActions(
            isRead: message.isRead,
            toggleRead: { Task { await toggleRead(message) } },
            delete: { Task { await delete(message) } },
            copy: { Clipboard.copy(Self.copyText(for: message)) },
            // tap-rule: runs only from the Open Link menu command (AppCommands).
            openLink: message.click.flatMap(URL.init(string:)).map { url in { openURL(url) } }
        )
    }

    /// Nine tenths of the visible height, so a line carries over, as a web
    /// browser pages.
    private func page(down: Bool) {
        guard let geometry = scrollGeometry.latest else { return }
        let step = geometry.containerSize.height * 0.9
        let bottom = max(0, geometry.contentSize.height - geometry.containerSize.height)
        let y = down
            ? min(geometry.contentOffset.y + step, bottom)
            : max(geometry.contentOffset.y - step, 0)
        withAnimation(.easeOut(duration: 0.2)) {
            scrollPosition.scrollTo(y: y)
        }
    }

    // MARK: - Loading

    private func load(markingRead: Bool) async {
        let found = try? await environment.store.message(id: messageID)
        guard let found else {
            // Gone: deleted by sync (#6), or pruned. Close rather than show
            // a page for a message that isn't there, unless this is the first
            // load of a stale restore, which `RootView` already guards.
            message = nil
            hasLoaded = true
            RoutingLog.logger.notice("detail: message not in the store, closing")
            if path.last == messageID { path.removeLast() }
            return
        }
        if found != message {
            message = found
            blocks = found.isMarkdown ? MarkdownDocument.drawnBlocks(from: found.body) : []
        }
        hasLoaded = true

        // The marker moves on open whatever this says (#8). Only read state
        // follows the setting (#9).
        if markingRead, !found.isRead, environment.settings.marksReadOnOpen {
            try? await environment.store.setRead(found.id, true)
            message = try? await environment.store.message(id: messageID)
            await environment.sidebar.load()
        }
    }

    private func toggleRead(_ message: MessageSnapshot) async {
        try? await environment.store.setRead(message.id, !message.isRead)
        self.message = try? await environment.store.message(id: messageID)
        await environment.sidebar.load()
        await environment.messageList.load()
    }

    /// Back to the list (#42): the deleter's reload finds the message gone,
    /// and `load` closes the page, as for a `message_delete` from sync. The
    /// list's own row for it is gone by then too.
    private func delete(_ message: MessageSnapshot) async {
        await environment.deleter.delete([message.id], undoManager: MessageDeleter.menuUndoManager(undoManager))
    }

    private func topicTitle(for message: MessageSnapshot) -> String {
        environment.sidebar.topic(id: message.subscriptionID)?.title ?? "Message"
    }

    // MARK: - Actions

    private func perform(_ action: NtfyAction) {
        switch action.kind {
        case .view:
            // tap-rule: perform runs from the action's button.
            if let url = action.url.flatMap(URL.init(string:)) { openURL(url) }
        case .copy:
            Clipboard.copy(action.value ?? "")
            actionStatus = "Copied."
        case .http:
            // Never on the tap alone: the request goes to a host the
            // publisher chose, so the reader sees where before it's sent.
            pendingHTTPAction = action
        case .broadcast, .unknown:
            break
        }
    }

    private func send(_ action: NtfyAction) async {
        guard action.httpRequest() != nil else { return }
        actionStatus = "Sending…"
        // tap-rule: send runs only from the confirmation dialog's Send Request button.
        actionStatus = await Self.sendHTTPAction(action)
    }

    /// Sends a confirmed `http` action and returns what the reader sees, or
    /// nil for an action with no request. Out of the view and with the
    /// session injectable, so the hostile-server tests drive the real path
    /// through the stub (#55).
    nonisolated static func sendHTTPAction(_ action: NtfyAction, session: URLSession = actionSession) async -> String? {
        guard let request = action.httpRequest(), let url = request.url else { return nil }
        do {
            // Only the status is shown. The body is the publisher's to
            // choose, so a little is read and the rest dropped unread (#48).
            // The reader confirmed one host, so a redirect stays on it (#50).
            let (_, response, _) = try await session.boundedData(
                for: request,
                limit: actionBodyLimit,
                overflow: .truncate,
                deadline: actionDeadline,
                followsRedirect: { followsActionRedirect($0, confirmed: url) }
            )
            return actionStatus(label: action.label, response: response)
        } catch {
            return "\(action.label): \(error.localizedDescription)"
        }
    }

    /// No cookie store and no cache, so an action URL learns nothing about the
    /// reader beyond the request itself. Ephemeral alone wasn't enough (#73,
    /// F-6c76d1bf6d): it still keeps cookies in memory for as long as the
    /// session lives, and this one lives as long as the app, so a host's
    /// `Set-Cookie` came back with every later action to it, from any message
    /// or topic, and linked them to one device. A `user:password@` in one
    /// action's URL signed in later actions to that host the same way (#97).
    ///
    /// The resource timeout bounds the whole exchange (#48). The default is
    /// seven days, and the request timeout only counts idle time, so a host
    /// that trickled its answer would leave "Sending…" up for good.
    nonisolated static let actionSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = actionTimeout
        return .keepingNothing(configuration)
    }()

    nonisolated static let actionTimeout: TimeInterval = 60

    /// The same minute, for `boundedData`, which needs a deadline of its own
    /// whatever the session says (#81).
    nonisolated static let actionDeadline: Duration = .seconds(60)

    /// The most of an action's response read (#48). Only its status is used.
    nonisolated static let actionBodyLimit = 64 << 10

    /// The confirmation showed one host, so a redirect is followed only on
    /// that scheme, host and port (#50).
    nonisolated static func followsActionRedirect(_ request: URLRequest, confirmed url: URL) -> Bool {
        SameOriginRedirect.allows(request.url, from: url)
    }

    /// What the reader sees after an `http` action. A 3xx here is a redirect
    /// off the confirmed host that wasn't followed (#50), so it names where
    /// the server pointed rather than giving a bare status.
    nonisolated static func actionStatus(label: ForeignName, response: URLResponse) -> String {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300:
            return "\(label): done."
        case 300..<400:
            let location = (http?.value(forHTTPHeaderField: "Location")).flatMap { URL(string: $0, relativeTo: http?.url) }
            if let host = location?.shownDestination {
                return "\(label): the server redirected to \(host), which Pondping didn't follow."
            }
            return "\(label): the server answered \(status)."
        default:
            return "\(label): the server answered \(status)."
        }
    }

    nonisolated static func confirmation(for action: NtfyAction) -> String {
        let request = action.httpRequest()
        let method = request?.httpMethod ?? "POST"
        // origin-rule: only shown, until #122 shows its WebOrigin
        let host = request?.url?.shownHost ?? "an unknown address"
        return "Sends a \(method) request to \(host)."
    }

    /// The title and body, as plain text.
    nonisolated static func copyText(for message: MessageSnapshot) -> String {
        [message.title, message.body]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n\n")
    }
}

/// The detail's latest scroll geometry, held outside SwiftUI's state so a
/// scroll doesn't redraw the page (#16).
private final class ScrollGeometryBox {
    var latest: ScrollGeometry?
}

/// Action buttons in a row that wraps, since ntfy allows up to three and
/// their labels are the publisher's.
private struct FlowingButtons: View {
    let actions: [NtfyAction]
    let perform: (NtfyAction) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.small) { buttons }
            VStack(alignment: .leading, spacing: Spacing.small) { buttons }
        }
    }

    private var buttons: some View {
        ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
            Button(action.label.text) { perform(action) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("detail.action.\(index)")
        }
    }
}

/// The system clipboard, on either platform.
enum Clipboard {
    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
