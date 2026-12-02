//
//  MarkdownDocument.swift
//  Pondping
//

import Foundation

/// One block of a rendered markdown body (#7).
///
/// **Why a block tree and not one `AttributedString`.** SwiftUI's `Text` draws
/// an `AttributedString`'s *inline* styles (emphasis, strong, code, links,
/// strikethrough) but ignores its `presentationIntent`, so a parsed document
/// shown as one `Text` runs every heading, list item and code block together
/// on one line, with no separators: Foundation doesn't insert newlines between
/// blocks. So the parse is split into blocks here, and `MarkdownView` lays
/// each one out as its own view. The inline runs stay `AttributedString`, which
/// `Text` already draws well. See `docs/notes/06-messages.md`.
nonisolated indirect enum MarkdownBlock: Hashable, Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    /// The text without its closing newline.
    case code(language: String?, text: String)
    case quote([MarkdownBlock])
    case list(ordered: Bool, items: [MarkdownListItem])
    case rule
    case table(header: [AttributedString], rows: [[AttributedString]])
}

nonisolated struct MarkdownListItem: Hashable, Sendable {
    /// The item's number as Foundation reports it (1-based, within its list).
    let ordinal: Int
    let blocks: [MarkdownBlock]
}

/// A message body parsed for display (#7).
nonisolated enum MarkdownDocument {

    /// Parses `source` with Foundation's CommonMark parser (GitHub-flavoured
    /// tables and strikethrough included) and folds its runs into blocks.
    ///
    /// Never throws. A body that won't parse comes back as one plain paragraph,
    /// so a malformed message still shows its words.
    static func blocks(from source: String) -> [MarkdownBlock] {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return [.paragraph(AttributedString(source))]
        }
        return blocks(from: parsed)
    }

    /// The block tree for an already parsed string. Separate so a test can
    /// feed it hand-built runs.
    static func blocks(from parsed: AttributedString) -> [MarkdownBlock] {
        let root = Node(kind: nil, identity: -1)
        for run in parsed.runs {
            var text = AttributedString(parsed[run.range])
            Self.neutraliseImage(in: &text, imageURL: run.imageURL)
            Self.keepSoftBreak(in: &text, intent: run.inlinePresentationIntent)
            // Outermost first, which is the order the tree is walked in.
            let path = (run.presentationIntent?.components ?? []).reversed()
            var node = root
            for component in path {
                node = node.child(kind: component.kind, identity: component.identity)
            }
            if path.isEmpty {
                // Text outside any block. Foundation doesn't produce it for
                // `.full`, but a paragraph is the honest guess if it ever does.
                node = node.child(kind: .paragraph, identity: -2)
            }
            node.text.append(text)
        }
        return root.children.compactMap(\.block)
    }

    /// Unformatted text for a row's preview: blocks joined by a space, so a
    /// heading and the paragraph after it don't run into one word.
    static func plainText(_ blocks: [MarkdownBlock]) -> String {
        blocks.map(plainText(of:)).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func plainText(of block: MarkdownBlock) -> String {
        switch block {
        case .heading(_, let text), .paragraph(let text):
            String(text.characters)
        case .code(_, let text):
            text
        case .quote(let blocks):
            plainText(blocks)
        case .list(_, let items):
            items.map { plainText($0.blocks) }.joined(separator: " ")
        case .rule:
            ""
        case .table(let header, let rows):
            ([header] + rows).flatMap { $0 }.map { String($0.characters) }.joined(separator: " ")
        }
    }

    /// **Images are never fetched.** A markdown image is a URL the publisher
    /// chose, and loading it would tell that host when the message was read,
    /// which Pondping doesn't do (#5 made the same call for message icons). The
    /// alt text stays, as a link to the image, so the reader can open it
    /// deliberately.
    private static func neutraliseImage(in text: inout AttributedString, imageURL: URL?) {
        guard let imageURL else { return }
        text.imageURL = nil
        if text.characters.isEmpty {
            text = AttributedString(imageURL.absoluteString)
        }
        if text.link == nil {
            text.link = imageURL
        }
    }

    /// **A single newline is a line break, as in ntfy's web app (#29).**
    /// CommonMark calls it a soft break and renders it as a space, but ntfy's
    /// web app draws markdown inside `white-space: pre-line`, so publishers
    /// write one fact per line and expect it to stay that way. #7 assumed the
    /// web app followed CommonMark, and server logins came out as one run-on
    /// line. Foundation gives a soft break its own `" "` run tagged
    /// `.softBreak`, so only that run changes; code blocks and hard breaks
    /// are untouched.
    private static func keepSoftBreak(
        in text: inout AttributedString,
        intent: InlinePresentationIntent?
    ) {
        guard let intent, intent.contains(.softBreak) else { return }
        var lineBreak = AttributedString("\n", attributes: text.runs.first?.attributes ?? .init())
        lineBreak.inlinePresentationIntent = intent.subtracting(.softBreak).union(.lineBreak)
        text = lineBreak
    }

    // MARK: - Tree

    /// A block being assembled. Consecutive runs of one block share its
    /// `identity`, so a run joins the last child when the identity matches
    /// and starts a new child when it doesn't.
    private final class Node {
        let kind: PresentationIntent.Kind?
        let identity: Int
        var children: [Node] = []
        var text = AttributedString()

        init(kind: PresentationIntent.Kind?, identity: Int) {
            self.kind = kind
            self.identity = identity
        }

        func child(kind: PresentationIntent.Kind, identity: Int) -> Node {
            if let last = children.last, last.identity == identity { return last }
            let node = Node(kind: kind, identity: identity)
            children.append(node)
            return node
        }

        var block: MarkdownBlock? {
            guard let kind else { return nil }
            switch kind {
            case .paragraph:
                return .paragraph(text)
            case .header(let level):
                return .heading(level: level, text: text)
            case .codeBlock(let language):
                var code = String(text.characters)
                if code.hasSuffix("\n") { code.removeLast() }
                return .code(language: language?.nonEmptyLanguage, text: code)
            case .thematicBreak:
                return .rule
            case .blockQuote:
                return .quote(children.compactMap(\.block))
            case .orderedList, .unorderedList:
                let items = children.enumerated().map { index, child in
                    var ordinal = index + 1
                    if case .listItem(let reported) = child.kind { ordinal = reported }
                    return MarkdownListItem(ordinal: ordinal, blocks: child.blockContents)
                }
                return .list(ordered: kind == .orderedList, items: items)
            case .table:
                var header: [AttributedString] = []
                var rows: [[AttributedString]] = []
                for row in children {
                    let cells = row.children.map(\.text)
                    if row.kind == .tableHeaderRow { header = cells } else { rows.append(cells) }
                }
                return .table(header: header, rows: rows)
            case .listItem, .tableHeaderRow, .tableRow, .tableCell:
                // Only reached through their parents above. Standing alone
                // they'd be a parser surprise, shown as what they contain.
                return blockContents.first ?? (text.characters.isEmpty ? nil : .paragraph(text))
            @unknown default:
                return children.isEmpty ? .paragraph(text) : .quote(children.compactMap(\.block))
            }
        }

        /// A list item's blocks. Text directly on the item (no paragraph
        /// inside) is kept as a paragraph rather than lost.
        var blockContents: [MarkdownBlock] {
            let blocks = children.compactMap(\.block)
            if blocks.isEmpty, !text.characters.isEmpty { return [.paragraph(text)] }
            return blocks
        }
    }
}

private extension String {
    nonisolated var nonEmptyLanguage: String? {
        let trimmed = trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
