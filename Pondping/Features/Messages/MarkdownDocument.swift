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
        guard containerColumns(source) <= maxContainerColumns, !tablesTooLarge(source),
              let parsed = try? AttributedString(markdown: source, options: options)
        else {
            // With its links, as in a plain body.
            return [.paragraph(linkingURLs ? PlainText.linkified(source) : AttributedString(source))]
        }
        return blocks(from: parsed, linkingURLs: linkingURLs)
    }

    /// The blocks the detail draws: `source` parsed, or the whole of it as
    /// one plain paragraph when it would take more than `maxDrawnTexts` views
    /// (#104). Previews don't come through here, since they draw no blocks.
    static func drawnBlocks(from source: String) -> [MarkdownBlock] {
        limitingLinks(drawable(blocks(from: source), source: source))
    }

    /// `blocks`, unless they'd take more than `maxDrawnTexts` views: then
    /// `source` as one paragraph, with its links. Shared with
    /// `AlignedText.plainBlocks`, which splits a plain body at blank lines
    /// and so can make as many blocks as markdown can.
    static func drawable(_ blocks: [MarkdownBlock], source: String) -> [MarkdownBlock] {
        drawnTexts(blocks) > maxDrawnTexts ? [.paragraph(PlainText.linkified(source))] : blocks
    }

    /// The most links one message body offers (#132).
    ///
    /// **Why a cap.** Each link costs layout on the main thread. In one
    /// `Text`, 4,000 of them, which fit in a 32 KB body, took 1.4 s on a Mac,
    /// growing with the square of the count, and 0.12 s on an M1 iPad. At
    /// 1,000 it's 0.11 s and 0.03 s. A stock server's 4 KB body can't
    /// hold that many, so only a raised size limit or a hostile server gets here.
    /// See `docs/notes/85-performance-sweep.md`.
    static let maxLinks = 1_000

    /// `blocks` with only the first `maxLinks` links in reading order. The
    /// words of the rest stay, and can't be tapped. For the whole body and
    /// not each text, so spreading links over paragraphs doesn't get past it.
    static func limitingLinks(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var left = maxLinks
        return limitingLinks(blocks, left: &left)
    }

    private static func limitingLinks(_ blocks: [MarkdownBlock], left: inout Int) -> [MarkdownBlock] {
        blocks.map { block in
            switch block {
            case .heading(let level, let text): .heading(level: level, text: limitingLinks(text, left: &left))
            case .paragraph(let text): .paragraph(limitingLinks(text, left: &left))
            case .aligned(let text): .aligned(limitingLinks(text, left: &left))
            case .code, .rule: block
            case .quote(let inner): .quote(limitingLinks(inner, left: &left))
            case .list(let ordered, let items):
                .list(ordered: ordered, items: items.map {
                    MarkdownListItem(ordinal: $0.ordinal, blocks: limitingLinks($0.blocks, left: &left))
                })
            case .table(let header, let rows):
                .table(
                    header: header.map { limitingLinks($0, left: &left) },
                    rows: rows.map { row in row.map { limitingLinks($0, left: &left) } }
                )
            }
        }
    }

    private static func limitingLinks(_ text: AttributedString, left: inout Int) -> AttributedString {
        for (link, range) in text.runs[\.link] where link != nil {
            guard left > 0 else {
                // Everything from here on, in one change.
                var cut = text
                cut[range.lowerBound..<cut.endIndex].link = nil
                return cut
            }
            left -= 1
        }
        return text
    }

    /// The most texts `MarkdownView` builds for one message (#104,
    /// X-aba64a1b07).
    ///
    /// **Why a cap.** Its stacks and grids aren't lazy, and layout runs on the
    /// main thread. On a Mac each paragraph or table cell took about 0.23 ms
    /// and each list item (a marker and a paragraph) 0.5 ms, so a 32 KB body
    /// of `- a` lines froze the app for about 4 s when it was opened. At
    /// 1,000 it's about a quarter of a second, and one `Text` holding 28 KB
    /// takes 0.05 s. Lazy stacks weren't used instead because they don't
    /// nest, and a `Grid` has no lazy form that lines its columns up.
    /// See `docs/notes/65-markdown-limits.md`.
    static let maxDrawnTexts = 1_000

    /// The views `blocks` take, near enough: one for each block, table cell
    /// and list marker.
    static func drawnTexts(_ blocks: [MarkdownBlock]) -> Int {
        blocks.reduce(0) { total, block in
            let texts = switch block {
            case .heading, .paragraph, .aligned, .code, .rule: 1
            case .quote(let inner): 1 + drawnTexts(inner)
            case .list(_, let items): items.reduce(0) { $0 + 1 + drawnTexts($1.blocks) }
            case .table(let header, let rows): rows.reduce(header.count) { $0 + $1.count }
            }
            return total + texts
        }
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
            let path = Self.cappedPath(run.presentationIntent?.components ?? [])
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

    /// The most block levels a body is drawn with (#74). Deeper levels fold
    /// into the deepest one kept.
    ///
    /// **Why a cap.** Foundation's parser returns one `PresentationIntent`
    /// component per `>`, with no limit: 32,000 `>` before a word (32 KB, the
    /// stored body's cap) parse in 6 ms into a run 32,001 levels deep. The
    /// tree below, the `MarkdownBlock` it builds (its hashing, equality and
    /// `plainText`) and `MarkdownView` are all recursive, one call per level,
    /// and in an optimised build the walk overflowed a 512 KB stack (the
    /// notification extension's and Swift concurrency's threads) at 700
    /// levels and the iPhone's 1 MB main thread at 2,000: a 2 KB body, inside
    /// ntfy's default 4 KB limit, that crashed the app every time its row
    /// was drawn. The parse itself is iterative and didn't overflow at any
    /// depth, so the recursion is capped here; `maxContainerColumns` bounds
    /// what the parse costs.
    /// See `docs/notes/42-image-size-and-markdown-depth.md`.
    ///
    /// 32 is far past anything written by hand: a quote in a list five
    /// levels deep is about a dozen components.
    static let maxDepth = 32

    /// The furthest column a quote or a list may open at before the body is
    /// shown as plain text instead of parsed (#120, F-8a401b4bd5).
    ///
    /// **Why a check before the parse as well as `maxDepth`.** The parse
    /// isn't recursive, but every inline run carries its whole chain of
    /// components, so its time and memory grow with depth times runs. Quotes
    /// have no depth limit in Foundation's parser (#74). Lists have one, about
    /// 100 levels, but only for the markers on one line: indented under one
    /// another over several lines they nest without limit, and a 32 KB body
    /// 1,500 lists deep peaked at 2.6 GB on a Mac.
    ///
    /// 40 is 20 nested bullets, 10 when they're indented with tabs, or 40
    /// quotes. The worst body found at the limit peaked at about 120 MB for
    /// 32 KB and 17 MB for 4 KB. A plain-text body still shows every word.
    /// See `docs/notes/77-markdown-columns.md`.
    static let maxContainerColumns = 40

    /// The furthest column at which `source` could open a quote or a list,
    /// counting the marker: an upper bound on how many components deep the
    /// parser can nest it, whatever the mix and over however many lines. One
    /// pass over the bytes.
    ///
    /// **Why columns.** The checks before this one counted what they knew the
    /// parser nested, and each audit found something it nested that they
    /// didn't count (#47, #74, #80, #104). A column can't be reused: for a
    /// container to open inside another, the outer one's marker or
    /// indentation has to come first on that same line. A quote is one
    /// component and at least one column; a list is two (the list and its
    /// item) and at least two, the marker and the space after it.
    /// `columnsBoundTheParsersDepth` checks that against the real parser.
    ///
    /// **Only where a marker is, not every line's indentation.** Text after
    /// spaces opens nothing, so it can't be deeper than the marker lines
    /// above it. That leaves deeply indented code and right-aligned text
    /// alone. A list marker also needs a space or the line's end after it,
    /// so a rule of 80 dashes, `**bold**` and `12.5` aren't markers. What's
    /// left over-counts, a `- ` far into a code block for one, which only
    /// costs that message its formatting. Code blocks aren't exempt, because
    /// telling where one ends means agreeing with the parser about it.
    ///
    /// **One byte order mark at the start is skipped (#104, F-714ea60e6b)**,
    /// because the parser skips it. A second one, or one on a later line, is
    /// text to the parser and nothing after it opens.
    static func containerColumns(_ source: String) -> Int {
        enum State {
            /// Only spaces and markers so far: a container can open here.
            case open
            /// In the digits of what may be an ordered item's number.
            case number
            /// After a list marker, which counts only if a space, a tab or
            /// the line's end is next.
            case marker
            /// Past anything that can open a container.
            case text
        }
        var state = State.open
        var column = 0
        var furthest = 0
        let bytes = source.utf8
        for byte in bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes[...] {
            if byte == 0x0A || byte == 0x0D {
                if state == .marker { furthest = max(furthest, column + 1) }
                state = .open
                column = 0
                continue
            }
            if state == .text { continue }
            switch byte {
            // Vertical tab and form feed end a marker too, and are then text.
            case 0x20, 0x09, 0x0B, 0x0C:
                if state == .marker { furthest = max(furthest, column + 1) }
                state = state == .number || byte == 0x0B || byte == 0x0C ? .text : .open
                // A tab runs to the next multiple of four, as in CommonMark.
                column = byte == 0x09 ? (column / 4 + 1) * 4 : column + 1
            case UInt8(ascii: ">") where state == .open:
                column += 1
                furthest = max(furthest, column)
            case UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"):
                state = state == .open ? .marker : .text
                column += 1
            case UInt8(ascii: "0")...UInt8(ascii: "9") where state != .marker:
                state = .number
                column += 1
            case UInt8(ascii: "."), UInt8(ascii: ")"):
                state = state == .number ? .marker : .text
                column += 1
            default:
                state = .text
            }
        }
        return state == .marker ? max(furthest, column + 1) : furthest
    }

    /// The most table cells a body may ask the parser for before it's shown
    /// as plain text instead (#104, F-c12acf0c12).
    ///
    /// **Why a check before the parse.** The parser fills each short row up to
    /// the header's column count, and gives up only near 500,000 cells. The
    /// filled cells never reach the `AttributedString`, but they're built
    /// first: a 4 KB body of 680 columns and 686 one-letter rows took about
    /// 90 MB. A row of real cells costs at least two bytes a cell, so 10,000
    /// is a 20 KB table with nothing but single letters in it.
    static let maxTableCells = 10_000

    /// Whether the tables `source` could hold add up to more than
    /// `maxTableCells`. One pass over the bytes.
    ///
    /// **An upper bound, not a parse.** A blank line ends a table, so every
    /// stretch of lines between blank ones counts as one, at its widest
    /// line's pipes plus one for every line. Finding the real header and
    /// delimiter rows would be closer, and would be one more place to
    /// disagree with the parser, which is what #80 and the byte order mark
    /// were. Lines without a pipe in their stretch cost nothing.
    static func tablesTooLarge(_ source: String) -> Bool {
        var cells = 0
        var lines = 0
        var widest = 0
        var pipes = 0
        var isBlank = true
        var previous: UInt8 = 0

        /// Closes a line, and the stretch with it when the line is blank.
        /// Neither count can pass the body's length, so nothing overflows.
        func endLine() {
            if isBlank {
                cells += widest == 0 ? 0 : (widest + 1) * lines
                lines = 0
                widest = 0
            } else {
                lines += 1
                widest = max(widest, pipes)
            }
            pipes = 0
            isBlank = true
        }

        for byte in source.utf8 {
            switch byte {
            // The second half of CRLF, not a blank line of its own.
            case 0x0A where previous == 0x0D: break
            case 0x0A, 0x0D: endLine()
            case 0x20, 0x09: break
            default:
                isBlank = false
                if byte == UInt8(ascii: "|") { pipes += 1 }
            }
            previous = byte
        }
        endLine()
        // The last line may not have been blank, so its stretch is still open.
        endLine()
        return cells > maxTableCells
    }

    /// A run's components outermost first, cut to `maxDepth`. The innermost
    /// is kept, since it's the block that holds the text (a paragraph,
    /// heading, code block or cell); the levels dropped are the deepest of
    /// its containers. Each kept component keeps its identity, so runs that
    /// shared a block still share it.
    ///
    /// Foundation lists components innermost first. Only the kept ones are
    /// copied, so a deep paragraph with thousands of inline runs costs
    /// `maxDepth` per run, not its depth.
    private static func cappedPath(_ components: [PresentationIntent.IntentType]) -> [PresentationIntent.IntentType] {
        guard components.count > maxDepth, let innermost = components.first else { return components.reversed() }
        return components.suffix(maxDepth - 1).reversed() + [innermost]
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
            guard string.contains("\\"), BareURL.isWhole(string) else { return }
            attributes.link = nil
        }
        let lowered = string.lowercased()
        guard lowered.contains("://") || lowered.contains("www.") || lowered.contains("www\\.") else { return }

        var unescaped = ""
        var copied = string.startIndex
        for found in BareURL.all(in: string) where !found.isGlued {
            // Glued to a word, it isn't a URL, so it's left as it was.
            unescaped += string[copied..<found.url.lowerBound]
            unescaped += string[found.url].replacing(/\\([!-\/:-@\[-`{-~])/) { String($0.output.1) }
            copied = found.url.upperBound
        }
        unescaped += string[copied...]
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

/// A bare URL as GFM's autolink extension finds one (#31): a scheme and
/// `://`, or `www.` (perhaps escaped), running to whitespace or `<`, though
/// an escaped `\<` is Apprise's and part of the URL's text.
///
/// **A hand-written scan, not a `Regex` (#47).** This was the regex
/// `([A-Za-z0-9\\]??)((?:[A-Za-z][A-Za-z0-9+.\-]*:\/\/|[Ww][Ww][Ww]\\?\.)(?:\\<|[^\s<])*)`.
/// Unanchored, it tried the scheme at every letter of a long word, ran to the
/// word's end each time looking for `://`, and backtracked: quadratic in the
/// word's length, and Swift's `Regex` has no literal-prefix search to skip
/// that. A body of `x:// ` and 8 KB of letters took 1.7 s, on the main actor
/// for a list row and in the notification extension, and a 1 MiB body hours.
/// This finds the same matches, in the same places, in one pass:
/// `MarkdownBacktrackingTests` checks it against the regex on random text.
nonisolated struct BareURL {
    /// The match: the URL, and the character in front when that glues it to
    /// a word.
    let range: Range<String.Index>
    let url: Range<String.Index>

    /// Glued to a word (`1https://…`, `xwww.…`), so not a URL. It's still
    /// a match, because the regex's leftmost-match search resumed after it.
    var isGlued: Bool { range.lowerBound != url.lowerBound }

    /// Every match, left to right, as `string.matches(of:)` gave them.
    static func all(in string: String) -> [BareURL] {
        var found: [BareURL] = []
        let end = string.endIndex
        var searchFrom = string.startIndex
        var index = searchFrom
        while index < end {
            guard isSchemeCharacter(string[index]) else {
                index = string.index(after: index)
                continue
            }
            // One run of scheme characters. A scheme ends at the first
            // character outside them, so it can only start in this run, at
            // its first letter, and only if `://` follows the run. `www` is
            // letters, so it can't start before that letter.
            var firstLetter: String.Index?
            var firstWWW: String.Index?
            var runEnd = index
            while runEnd < end, isSchemeCharacter(string[runEnd]) {
                if firstLetter == nil, isLetter(string[runEnd]) { firstLetter = runEnd }
                if firstWWW == nil, startsWWW(string, at: runEnd) { firstWWW = runEnd }
                runEnd = string.index(after: runEnd)
            }
            let schemeStart = string[runEnd...].hasPrefix("://") ? firstLetter : nil
            guard let start = schemeStart ?? firstWWW else {
                index = runEnd
                continue
            }
            var lower = start
            if start > searchFrom {
                let before = string.index(before: start)
                if isGlue(string[before]) { lower = before }
            }
            let upper = tailEnd(string, from: start)
            found.append(BareURL(range: lower..<upper, url: start..<upper))
            // The tail stops at whitespace, `<` or the end, none of which is
            // a scheme character, so the next run starts afresh.
            searchFrom = upper
            index = upper
        }
        return found
    }

    /// Whether all of `string` is one bare URL, perhaps glued, as
    /// `string.wholeMatch(of:)` said.
    static func isWhole(_ string: String) -> Bool {
        guard let first = all(in: string).first else { return false }
        return first.range == string.startIndex..<string.endIndex
    }

    /// `[A-Za-z]`. `asciiValue` alone would call `"\r\n"` a newline.
    private static func isLetter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let value = character.asciiValue else { return false }
        return (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
    }

    /// `[A-Za-z0-9+.\-]`
    private static func isSchemeCharacter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let value = character.asciiValue else { return false }
        return isLetter(character) || (0x30...0x39).contains(value) || "+.-".utf8.contains(value)
    }

    /// `[A-Za-z0-9\\]`
    private static func isGlue(_ character: Character) -> Bool {
        character == "\\" || (isSchemeCharacter(character) && !"+.-".contains(character))
    }

    /// `[Ww][Ww][Ww]\\?\.` at `index`.
    private static func startsWWW(_ string: String, at index: String.Index) -> Bool {
        var index = index
        for expected: [Character] in [["W", "w"], ["W", "w"], ["W", "w"], [".", "\\"]] {
            guard index < string.endIndex, expected.contains(string[index]) else { return false }
            if string[index] == "\\" {
                index = string.index(after: index)
                return index < string.endIndex && string[index] == "."
            }
            index = string.index(after: index)
        }
        return true
    }

    /// The end of `(?:\\<|[^\s<])*` from `index`: whitespace or a `<` ends it,
    /// unless a backslash escapes the `<`.
    private static func tailEnd(_ string: String, from index: String.Index) -> String.Index {
        var index = index
        while index < string.endIndex {
            let character = string[index]
            if character == "\\" {
                let next = string.index(after: index)
                index = next < string.endIndex && string[next] == "<" ? string.index(after: next) : next
                continue
            }
            if character == "<" || character.isWhitespace { break }
            index = string.index(after: index)
        }
        return index
    }
}

private extension String {
    nonisolated var nonEmptyLanguage: String? {
        let trimmed = trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
