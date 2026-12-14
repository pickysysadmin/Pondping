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
    /// A paragraph whose lines line up in columns, drawn in monospace and
    /// scrolling sideways (#31). Its tabs are already expanded. See
    /// `AlignedText`.
    case aligned(AttributedString)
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
    ///
    /// `linkingURLs` off skips linking bare URLs (#31), which needs an
    /// `NSDataDetector`: a preview only wants the words, and the notification
    /// extension's memory is tight (#17).
    static func blocks(from source: String, linkingURLs: Bool = true) -> [MarkdownBlock] {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return [.paragraph(AttributedString(source))]
        }
        return blocks(from: parsed, linkingURLs: linkingURLs)
    }

    /// The block tree for an already parsed string. Separate so a test can
    /// feed it hand-built runs.
    static func blocks(from parsed: AttributedString, linkingURLs: Bool = true) -> [MarkdownBlock] {
        let root = Node(kind: nil, identity: -1)
        for run in parsed.runs {
            var text = AttributedString(parsed[run.range])
            Self.neutraliseImage(in: &text, imageURL: run.imageURL)
            Self.keepSoftBreak(in: &text, intent: run.inlinePresentationIntent)
            Self.repairBareURLs(in: &text, intent: run.inlinePresentationIntent, linking: linkingURLs)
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

    /// A body's preview text, parsed without linking URLs, which a preview
    /// doesn't show.
    static func plainText(from source: String) -> String {
        plainText(blocks(from: source, linkingURLs: false))
    }

    private static func plainText(of block: MarkdownBlock) -> String {
        switch block {
        case .heading(_, let text), .paragraph(let text), .aligned(let text):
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
        // Foundation stands an object replacement character (U+FFFC) in for
        // an image with no alt text, which `Text` draws as a box (#31).
        if text.characters.allSatisfy({ $0 == "\u{FFFC}" }) {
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

    /// **Bare URLs lose their backslash escapes (#31).** Apprise turns a
    /// plain-text body into markdown by escaping every syntax character, so
    /// `https://www.example.com/a-b.html` arrives as
    /// `https://www\.example\.com/a\-b\.html`. Everywhere else
    /// CommonMark drops those backslashes, but cmark-gfm's autolink extension
    /// takes a `scheme://` URL's raw text before escapes are processed, and
    /// the URL it builds from that isn't valid, so Foundation keeps the raw
    /// text, backslashes and all, and no link. ntfy's web app uses plain
    /// CommonMark and shows the URL cleanly.
    ///
    /// Repaired after parsing rather than before, so nothing else about the
    /// parse changes: the URL text is unescaped, as CommonMark would have
    /// done, and then the URLs in a run that has no link yet are linked, as
    /// they are in a plain body. That also links an escaped `www.` URL, whose
    /// text Foundation does unescape but leaves unlinked. Code is left alone,
    /// because there a backslash is the publisher's.
    private static func repairBareURLs(
        in text: inout AttributedString,
        intent: InlinePresentationIntent?,
        linking: Bool
    ) {
        if intent?.contains(.code) == true { return }
        guard var attributes = text.runs.first?.attributes else { return }
        var string = String(text.characters)
        if attributes.link != nil {
            // A link already. When the host has no dot (`https://nas/a\-b`),
            // Foundation does link the raw text, with the backslash
            // percent-encoded into the URL. That's the only linked run that
            // is a bare URL with a backslash in it: a `[text](url)` link's
            // text has had its escapes processed. Anything else is the
            // publisher's link and stays as it is.
            guard string.contains("\\"), string.wholeMatch(of: Self.bareURL) != nil else { return }
            attributes.link = nil
        }
        let lowered = string.lowercased()
        guard lowered.contains("://") || lowered.contains("www.") || lowered.contains("www\\.") else { return }

        let unescaped = string.replacing(Self.bareURL) { match in
            let (whole, before, url) = match.output
            // Glued to a word, it isn't a URL, so it's left as it was.
            guard before.isEmpty else { return String(whole) }
            return String(url).replacing(/\\([!-\/:-@\[-`{-~])/) { String($0.output.1) }
        }
        if unescaped != string || text.runs.first?.link != attributes.link {
            string = unescaped
            text = AttributedString(string, attributes: attributes)
        }
        guard linking else { return }
        for (range, url) in Self.webLinks(in: string) {
            guard let lower = AttributedString.Index(range.lowerBound, within: text),
                  let upper = AttributedString.Index(range.upperBound, within: text)
            else { continue }
            text[lower..<upper].link = url
        }
    }

    /// A bare URL as GFM's autolink extension finds one: a scheme and `://`,
    /// or `www.` (perhaps escaped), running to whitespace or `<`, though an
    /// escaped `\<` is Apprise's and part of the URL's text. The first
    /// capture is the character in front when that glues it to a word; it's a
    /// capture because Swift's `Regex` has no lookbehind.
    nonisolated(unsafe) private static let bareURL =
        /([A-Za-z0-9\\]??)((?:[A-Za-z][A-Za-z0-9+.\-]*:\/\/|[Ww][Ww][Ww]\\?\.)(?:\\<|[^\s<])*)/

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The URLs in `string` that a reader would call a web address: written
    /// with a scheme or starting `www.`. `NSDataDetector` also links bare
    /// domains and emails, which markdown doesn't, so those are left out.
    private static func webLinks(in string: String) -> [(Range<String.Index>, URL)] {
        guard let detector else { return [] }
        return detector.matches(in: string, range: NSRange(string.startIndex..., in: string)).compactMap { match in
            guard let url = match.url, let range = Range(match.range, in: string) else { return nil }
            let written = string[range].lowercased()
            guard written.contains("://") || written.hasPrefix("www.") else { return nil }
            return (range, url)
        }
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
                return AlignedText.isAligned(String(text.characters))
                    ? .aligned(AlignedText.expandingTabs(text))
                    : .paragraph(text)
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
