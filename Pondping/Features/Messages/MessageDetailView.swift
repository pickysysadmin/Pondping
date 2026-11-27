//
//  MessageDetailView.swift
//  Pondping
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One message in full (#7): its header, the body (markdown when the
/// publisher sent `text/markdown`), the click URL, action buttons, and the
/// attachment, which #10 makes downloadable.
///
/// Opening it marks the message read. The list keeps it visible as the sticky
/// message, so the reader can mark it unread again on the way back.
struct MessageDetailView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var dynamicTypeScale: Double = 1

    let messageID: MessageID
    @Binding var path: [MessageID]

    @State private var message: MessageSnapshot?
    @State private var blocks: [MarkdownBlock] = []
    @State private var hasLoaded = false
    @State private var pendingHTTPAction: NtfyAction?
    @State private var actionStatus: String?

    /// The body's size and family (#9), apart from the list's, times
    /// Dynamic Type.
    private var typography: ListTypography {
        var typography = environment.settings.bodyTypography
        typography.dynamicTypeScale = dynamicTypeScale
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
        .background(Palette.background)
        .accessibilityIdentifier("detail.root")
        .navigationTitle(message.map { topicTitle(for: $0) } ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbar }
        .task(id: messageID) {
            await load(markingRead: true)
        }
        // Every sync write and read-state change reloads the list, and this
        // reloads with it. A `message_delete` for the open message (#6) then
        // finds nothing, and the detail closes itself.
        .onChange(of: environment.messageList.revision) {
            Task { await load(markingRead: false) }
        }
        .confirmationDialog(
            pendingHTTPAction?.label ?? "",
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
            Text(Self.confirmation(for: action))
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func content(_ message: MessageSnapshot) -> some View {
        let row = MessageRow(message)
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
                if message.title?.isEmpty == false {
                    Text(row.headline)
                        .font(typography.detailTitle)
                        .foregroundStyle(Palette.primaryText)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("detail.title")
                } else if case let emoji = EmojiTags.split(message.tags).emoji, !emoji.isEmpty {
                    // No title to put them in front of, so they lead the body.
                    Text(emoji).font(typography.detailTitle)
                }
                if !row.tagWords.isEmpty {
                    Text(row.tagWords.joined(separator: " · "))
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
                attachmentSection(attachment)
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
            Text(PlainText.linkified(message.body))
                .font(typography.detailBody)
                .foregroundStyle(Palette.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func linkButton(_ url: URL) -> some View {
        Button {
            openURL(url)
        } label: {
            Label(url.host() ?? url.absoluteString, systemImage: "arrow.up.right.square")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Open link, \(url.host() ?? url.absoluteString)")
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

    /// The slot #10 fills with a download that outlives the server's cache.
    /// For now it says what's attached, without fetching it.
    private func attachmentSection(_ attachment: AttachmentSnapshot) -> some View {
        HStack(spacing: Spacing.medium) {
            Image(systemName: "paperclip")
                .foregroundStyle(Palette.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(attachment.name)
                    .font(typography.detailBody)
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let size = attachment.size {
                    Text(size.formatted(.byteCount(style: .file)))
                        .font(typography.messageTag)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.medium)
        .background(Palette.selection, in: .rect(cornerRadius: Metrics.cornerRadius * 2))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("detail.attachment")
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
            }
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
            if path.last == messageID { path.removeLast() }
            return
        }
        if found != message {
            message = found
            blocks = found.isMarkdown ? MarkdownDocument.blocks(from: found.body) : []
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

    private func topicTitle(for message: MessageSnapshot) -> String {
        environment.sidebar.topic(id: message.subscriptionID)?.title ?? "Message"
    }

    // MARK: - Actions

    private func perform(_ action: NtfyAction) {
        switch action.kind {
        case .view:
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
        guard let request = action.httpRequest() else { return }
        actionStatus = "Sending…"
        do {
            let (_, response) = try await Self.actionSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            actionStatus = (200..<300).contains(status)
                ? "\(action.label): done."
                : "\(action.label): the server answered \(status)."
        } catch {
            actionStatus = "\(action.label): \(error.localizedDescription)"
        }
    }

    /// Ephemeral: no cookies or cache shared with anything else, so an action
    /// URL learns nothing about the reader beyond the request itself.
    private static let actionSession = URLSession(configuration: .ephemeral)

    nonisolated static func confirmation(for action: NtfyAction) -> String {
        let request = action.httpRequest()
        let method = request?.httpMethod ?? "POST"
        let host = request?.url?.host() ?? action.url ?? ""
        return "Sends a \(method) request to \(host)."
    }

    /// The title and body, as plain text.
    nonisolated static func copyText(for message: MessageSnapshot) -> String {
        [message.title, message.body]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n\n")
    }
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
            Button(action.label) { perform(action) }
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
