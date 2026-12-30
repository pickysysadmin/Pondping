//
//  AttachmentTextView.swift
//  Pondping
//

import SwiftUI

/// A markdown file that came as an attachment, read as a message body is
/// (#147).
///
/// **Why files need this.** A message too long for ntfy arrives as a file:
/// Apprise uploads anything over 8,000 bytes as `<uuid>.txt`, and ntfy does the
/// same with a long body (`attachment.txt`). The words are still the
/// publisher's markdown, but Quick Look shows a text file as it is, so a
/// ChangeDetection.io alert that Apprise had escaped read
/// `https://www\.example\.com had a change\.`
nonisolated enum AttachmentMarkdown {

    /// The largest file drawn here. Anything longer opens in Quick Look.
    ///
    /// A stored body stops at 32 KB, but a file is only this long because the
    /// message didn't fit, so the same limit would leave out what this is for.
    /// Twice that takes the worst file found 1.2 s and 250 MB on a Mac, and
    /// nothing is parsed until the reader taps Open. See `docs/notes/91-markdown-attachments.md`.
    static let maxBytes = 64 << 10

    /// What ntfy writes as the message when the publisher sent only a file
    /// (`defaultAttachmentMessage` in its `server.go`).
    private static let noMessagePrefix = "You received a file: "

    /// Whether the file is markdown: it says so itself, or it's plain text
    /// that **is** the message.
    ///
    /// ntfy names a file's type from its bytes, so markdown is `text/plain`,
    /// and only the message carries the publisher's `Markdown` header. That
    /// header is about the message, though. When the publisher wrote one, a
    /// text file next to it is something else, a log for instance, whose `*`
    /// and `#` are literal. So the header counts for the file only when ntfy
    /// had to fill in the message.
    static func isMarkdown(_ message: MessageSnapshot, _ attachment: AttachmentSnapshot, file: URL) -> Bool {
        let type = attachment.type?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let fileExtension = file.pathExtension.lowercased()
        if type == "text/markdown" || ["md", "markdown"].contains(fileExtension) { return true }
        guard message.isMarkdown, message.body.isEmpty || message.body.hasPrefix(noMessagePrefix) else { return false }
        return type.map { $0 == "text/plain" } ?? (fileExtension == "txt")
    }

    /// The file's blocks, under every limit a body has (`drawnBlocks`), or nil
    /// when it's gone, over `maxBytes` or not UTF-8, which Quick Look can still
    /// try. Off the main actor, because a crafted file takes a second.
    @concurrent
    static func blocks(of file: URL) async -> [MarkdownBlock]? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        // One more than fits, so a longer file is noticed without reading it.
        guard let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return MarkdownDocument.drawnBlocks(from: text)
    }
}

/// A markdown attachment, parsed and ready to show.
struct AttachmentDocument: Identifiable {
    let id = UUID()
    let name: ForeignName
    let file: URL
    let blocks: [MarkdownBlock]
}

/// The page Open shows for a markdown attachment (#147): the file drawn like
/// a message, in the reader's own font and size. Share still hands over the
/// file as it was sent.
struct AttachmentTextView: View {

    let document: AttachmentDocument
    let typography: ListTypography

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                MarkdownView(blocks: document.blocks, typography: typography)
                    .textSelection(.enabled)
                    .padding(.horizontal, Spacing.large)
                    .padding(.vertical, Spacing.section)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            .background(Palette.background)
            .accessibilityIdentifier("attachmentText.root")
            .navigationTitle(document.name.text)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("attachmentText.done")
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: document.file)
                        .accessibilityIdentifier("attachmentText.share")
                }
            }
        }
        .tint(Palette.accent)
        #if os(macOS)
        .frame(width: 640, height: 560)
        #endif
    }
}
