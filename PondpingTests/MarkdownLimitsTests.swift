//
//  MarkdownLimitsTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Bodies whose parse, preview or layout cost far more than their size (#104,
/// fourth security audit). See `docs/notes/65-markdown-limits.md`.
@Suite("Markdown parse, preview and layout limits (#104)")
struct MarkdownLimitsTests {

    /// The slowest start of a body found for a row: the deepest list that's still parsed
    /// (#120), and two runs for every two bytes after it (#92).
    private static let slowBody = String(repeating: "- ", count: 20) + String(repeating: "a\n", count: 16_000)

    private static func snapshot(_ body: String, isMarkdown: Bool = true, title: String? = "Title") -> MessageSnapshot {
        MessageSnapshot(
            id: MessageID(subscriptionID: UUID(), ntfyID: "m1"),
            sequenceID: "m1", time: TestDate.reference, title: title, body: body,
            isMarkdown: isMarkdown, priority: 3, tags: [], click: nil, icon: nil,
            actions: [], isRead: false, readAt: nil, attachment: nil
        )
    }

    /// A table of `columns`, with `rows` rows that hold one cell each.
    private static func shortRows(columns: Int, rows: Int, newline: String = "\n", row: String = "|b") -> String {
        [String(repeating: "|a", count: columns) + "|", String(repeating: "|-", count: columns) + "|"]
            .joined(separator: newline) + newline + String(repeating: row + newline, count: rows)
    }

    /// Whether `blocks` is the whole of `source` as one paragraph. A `Bool`,
    /// because `#expect` on the blocks prints them when it fails, and these
    /// bodies filled a 2 GB result bundle, which left too little disk for the
    /// attachment tests after it.
    private static func isPlain(_ blocks: [MarkdownBlock], _ source: String) -> Bool {
        blocks == [.paragraph(AttributedString(source))]
    }

    // MARK: - F-714ea60e6b: byte order mark

    // THREAT-MODEL I18a
    @Test("F-714ea60e6b: quotes behind a byte order mark are counted")
    func quotesBehindByteOrderMark() {
        #expect(MarkdownDocument.containerColumns("\u{FEFF}" + String(repeating: ">", count: 50) + " x") == 50)
        #expect(MarkdownDocument.containerColumns("\u{FEFF}- " + String(repeating: ">", count: 50) + " x") == 52)
        let source = "\u{FEFF}" + String(repeating: ">", count: 16_000) + " word"
        let isPlain = Self.isPlain(MarkdownDocument.blocks(from: source), source)
        #expect(isPlain)
    }

    /// What `containerColumns` relies on. If this fails, the parser has changed
    /// and the check has to follow it.
    @Test("F-714ea60e6b: the parser skips one byte order mark, at the start only")
    func parserSkipsOneByteOrderMark() {
        func opensQuote(_ source: String) -> Bool {
            MarkdownDocument.blocks(from: source).contains { if case .quote = $0 { true } else { false } }
        }
        #expect(opensQuote("\u{FEFF}> x"))
        #expect(!opensQuote("\u{FEFF}\u{FEFF}> x"))
        #expect(!opensQuote("a\n\n\u{FEFF}> x"))
    }

    // MARK: - F-8a401b4bd5: lists nested over lines (#120)

    /// Lists indented under one another, `perLine` more on each line, then
    /// one-letter lines up to `size` bytes.
    private static func nestedOverLines(size: Int, perLine: Int, tabs: Bool) -> String {
        var source = ""
        var column = 0
        while true {
            let indent = tabs
                ? String(repeating: "\t", count: column / 4) + String(repeating: " ", count: column % 4)
                : String(repeating: " ", count: column)
            let line = indent + String(repeating: "- ", count: perLine) + "a\n"
            guard source.utf8.count + line.utf8.count <= size / 3 else { break }
            source += line
            column += perLine * 2
        }
        return source + String(repeating: "a\n", count: (size - source.utf8.count) / 2)
    }

    // THREAT-MODEL I18a
    @Test("F-8a401b4bd5: lists nested over many lines show as plain text", arguments: [1, 5, 98], [false, true])
    func listsNestedOverLines(perLine: Int, tabs: Bool) {
        let source = Self.nestedOverLines(size: 4_000, perLine: perLine, tabs: tabs)
        let isPlain = Self.isPlain(MarkdownDocument.blocks(from: source), source)
        #expect(isPlain)
        // Only counted, not parsed: without the limit, parsing one of these in
        // a Debug build took 11 GB.
        let large = Self.nestedOverLines(size: 32_000, perLine: perLine, tabs: tabs)
        #expect(MarkdownDocument.containerColumns(large) > MarkdownDocument.maxContainerColumns)
        // A tab after each marker as well as before it.
        let tabbed = (0..<30).map { String(repeating: "\t", count: $0) + "-\ta\n" }.joined()
        let tabbedIsPlain = Self.isPlain(MarkdownDocument.blocks(from: tabbed), tabbed)
        #expect(tabbedIsPlain)
    }

    // THREAT-MODEL I18a
    @Test("F-8a401b4bd5: the limit is inclusive, on one line and over several")
    func columnLimitIsInclusive() {
        func isParsed(_ source: String) -> Bool { !Self.isPlain(MarkdownDocument.blocks(from: source), source) }
        func onOneLine(_ levels: Int) -> String { String(repeating: "- ", count: levels) + "x" }
        func overLines(_ levels: Int) -> String {
            (0..<levels).map { String(repeating: "  ", count: $0) + "- x" }.joined(separator: "\n")
        }
        #expect(isParsed(onOneLine(20)) && isParsed(overLines(20)))
        #expect(!isParsed(onOneLine(21)) && !isParsed(overLines(21)))
        // Ten levels of tabs, for people who indent with those.
        #expect(isParsed((0..<10).map { String(repeating: "\t", count: $0) + "- x" }.joined(separator: "\n")))
        #expect(isParsed(String(repeating: ">", count: 40) + " x") && !isParsed(String(repeating: ">", count: 41) + " x"))
        // The end of the line ends a marker as a space does, and so does the body's.
        let deep = String(repeating: " ", count: 40)
        #expect(MarkdownDocument.containerColumns(deep + "-\n") == 42)
        #expect(MarkdownDocument.containerColumns(deep + "1.\r\n") == 43)
        #expect(MarkdownDocument.containerColumns(deep + "-") == 42)
        #expect(MarkdownDocument.containerColumns(deep + "-\u{0B}- - -") == 42)
    }

    private nonisolated static func rep(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }

    /// Ordinary text whose lines start with many of the bytes a marker is
    /// made of, or far from the margin.
    private nonisolated static let ordinary: [String] = {
        var bodies: [String] = []
        bodies.append(rep("-", 80))
        bodies.append(rep("*", 80))
        bodies.append("Heading\n" + rep("-", 72))
        bodies.append("```\n" + rep(" ", 60) + "return value\n" + rep("\t", 15) + "}\n```")
        bodies.append("```\n" + rep(" ", 60) + "-flag --other *pointer 12.5\n```")
        bodies.append(rep(" ", 60) + "right-aligned")
        bodies.append("120   340   560   780   910   120   340   560   780")
        bodies.append("  12.5  13.5  14.5  15.5  16.5  17.5  18.5  19.5")
        bodies.append(rep("-", 30) + " | " + rep("-", 30))
        bodies.append("text " + rep("- ", 60))
        return bodies
    }()

    @Test("F-8a401b4bd5: rules, indented code, columns and numbers keep their formatting", arguments: ordinary)
    func ordinaryPrefixes(source: String) {
        #expect(MarkdownDocument.containerColumns(source) <= MarkdownDocument.maxContainerColumns)
    }

    @Test("F-8a401b4bd5: a body shown as plain text keeps its links in the detail")
    func fallbackKeepsLinks() {
        let source = String(repeating: "- ", count: 30) + "https://a.example/x"
        guard case .paragraph(let text)? = MarkdownDocument.drawnBlocks(from: source).first else {
            Issue.record("not a paragraph")
            return
        }
        #expect(PlainText.links(in: text).map(\.url.absoluteString) == ["https://a.example/x"])
    }

    /// What the limit relies on, checked against the parser rather than
    /// against what we think it does: whatever the mix of markers and lines,
    /// no text is nested more components deep than `containerColumns` says.
    /// If this fails, the parser opens a container the check doesn't see.
    // THREAT-MODEL I18a
    @Test("F-8a401b4bd5: the parser never nests deeper than the columns counted")
    func columnsBoundTheParsersDepth() throws {
        var random = SeededRandom(seed: 120)
        let markers = [" ", "  ", "    ", "\t", ">", "> ", "- ", "-\t", "* ", "+ ", "1. ", "12) ", "-", "-\u{0B}"]
        let others = ["[ ] ", "[^a]: ", "a", "# ", "```", "|", "|-|", "<div>", "---", "\u{A0}", "\u{FEFF}", "123456789. ", "\u{0}"]
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible
        )
        var deepest = 0
        for round in 0..<20_000 {
            var source = round.isMultiple(of: 9) ? "\u{FEFF}" : ""
            var indent = 0
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                if Bool.random(using: &random) {
                    let columns = max(0, indent + Int.random(in: -3...3, using: &random))
                    source += Bool.random(using: &random)
                        ? String(repeating: " ", count: columns)
                        : String(repeating: "\t", count: columns / 4) + String(repeating: " ", count: columns % 4)
                }
                for _ in 0..<Int.random(in: 0...8, using: &random) {
                    let part = (round.isMultiple(of: 2) ? markers : markers + others).randomElement(using: &random)!
                    source += part
                    indent += part.count
                }
                source += (Bool.random(using: &random) ? "a" : "") + ["\n", "\n\n", "\r\n", "\r"].randomElement(using: &random)!
                indent = min(indent, 60)
            }
            source += "a"
            let depth = try AttributedString(markdown: source, options: options).runs.map { run in
                (run.presentationIntent?.components ?? []).count { component in
                    switch component.kind {
                    case .blockQuote, .orderedList, .unorderedList, .listItem: true
                    default: false
                    }
                }
            }.max() ?? 0
            deepest = max(deepest, depth)
            let columns = MarkdownDocument.containerColumns(source)
            if depth > columns {
                Issue.record("\(depth) components deep, counted as \(columns): \(source.debugDescription)")
                return
            }
        }
        // The bodies really were nested, so the comparison meant something.
        #expect(deepest > 15)
    }

    // MARK: - F-c12acf0c12: table cells

    // THREAT-MODEL I18b
    @Test("F-c12acf0c12: a small body asking for a huge table shows as plain text", arguments: ["\n", "\r\n", "\r"])
    func hugeTable(newline: String) {
        // 680 × 686 is 466,000 cells, from 4 KB.
        for row in ["|b", "b"] {
            let source = Self.shortRows(columns: 680, rows: 686, newline: newline, row: row)
            #expect(MarkdownDocument.tablesTooLarge(source))
            let isPlain = Self.isPlain(MarkdownDocument.blocks(from: source), source)
            #expect(isPlain)
        }
        // Several tables add up.
        let small = Self.shortRows(columns: 50, rows: 50, newline: newline)
        #expect(!MarkdownDocument.tablesTooLarge(small))
        #expect(MarkdownDocument.tablesTooLarge(Array(repeating: small, count: 5).joined(separator: newline)))
    }

    @Test("F-c12acf0c12: real tables, and long text without pipes, are still parsed")
    func ordinaryTables() {
        let table = "| Host | State |\n|---|---|\n" + String(repeating: "| nas | ok |\n", count: 300)
        #expect(!MarkdownDocument.tablesTooLarge(table))
        guard case .table(let header, let rows)? = MarkdownDocument.blocks(from: table).first else {
            Issue.record("not a table")
            return
        }
        #expect(header.count == 2)
        #expect(rows.count == 300)
        #expect(!MarkdownDocument.tablesTooLarge(String(repeating: "a\n", count: 16_000)))
        // Pipes in one paragraph don't count against the next one's lines.
        #expect(!MarkdownDocument.tablesTooLarge(String(repeating: "|", count: 200) + "\n \t\n" + String(repeating: "a\n", count: 5_000)))
    }

    // MARK: - F-5b75463d3c, F-a90e06fb59: list rows

    // THREAT-MODEL I18c
    @Test("F-a90e06fb59: a row reads only the start of a body", arguments: [true, false])
    func rowReadsStart(isMarkdown: Bool) throws {
        let body = String(repeating: "word ", count: 400) + "END"
        let preview = try #require(MessageRow(Self.snapshot(body, isMarkdown: isMarkdown)).preview)
        #expect(preview.hasPrefix("word word"))
        #expect(preview.hasSuffix("…"))
        #expect(preview.utf8.count <= MessageRow.previewBytes + "…".utf8.count)

        let untitled = MessageRow(Self.snapshot(body, isMarkdown: isMarkdown, title: nil))
        #expect(untitled.headline == preview)

        // One that fits is whole, with nothing added.
        let short = String(repeating: "a", count: MessageRow.previewBytes)
        #expect(MessageRow(Self.snapshot(short, isMarkdown: isMarkdown)).preview == short)
    }

    // THREAT-MODEL I18c
    @Test("F-5b75463d3c: the main actor stays free while a slow page is built", .timeLimit(.minutes(1)))
    @MainActor
    func pageIsBuiltOffTheMainActor() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        let count = 60
        let messages = try (0..<count).map { index in
            let line: [String: Any] = [
                "id": "slow\(index)", "time": 1_700_000_000 + index, "event": "message",
                "topic": "t", "message": Self.slowBody, "content_type": "text/markdown",
            ]
            return try JSONDecoder().decode(NtfyMessage.self, from: JSONSerialization.data(withJSONObject: line))
        }
        try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
        let scope = MessageScope.subscription(subscription.id)
        let stored = try await store.messages(matching: MessageQuery(scope: scope))
        try #require(stored.count == count)

        // What the page costs this machine now, so load can't fail the test.
        let clock = ContinuousClock()
        let cost = clock.measure { for message in stored { _ = MessageRow(message) } }

        let model = MessageListModel(messages: store)
        model.setScope(scope)
        var isLoading = true
        let load = Task {
            await model.load()
            isLoading = false
        }
        var longestGap = Duration.zero
        var last = clock.now
        while isLoading {
            try await Task.sleep(for: .milliseconds(1))
            longestGap = max(longestGap, clock.now - last)
            last = clock.now
        }
        await load.value
        #expect(model.matchCount == count)
        #expect(longestGap < cost / 2, "the main actor was held for \(longestGap) of a page that costs \(cost)")
    }

    // MARK: - X-aba64a1b07: layout

    // THREAT-MODEL I18c
    @Test("X-aba64a1b07: a body of too many blocks is drawn as one paragraph", arguments: [
        String(repeating: "a\n\n", count: 1_001),
        String(repeating: "---\n\n", count: 1_001),
        String(repeating: "- a\n", count: 501),
        "> " + String(repeating: "- a\n> ", count: 501),
        "|a|b|\n|-|-|\n" + String(repeating: "|b|c|\n", count: 500),
    ])
    func tooManyBlocks(source: String) {
        let texts = MarkdownDocument.drawnTexts(MarkdownDocument.blocks(from: source))
        #expect(texts > MarkdownDocument.maxDrawnTexts)
        let isPlain = Self.isPlain(MarkdownDocument.drawnBlocks(from: source), source)
        #expect(isPlain)
    }

    // THREAT-MODEL I18c
    @Test("X-aba64a1b07: a plain body with columns is held to the same limit")
    func tooManyAlignedChunks() {
        let chunk = "a\tb\nc\td\n\n"
        let few = AlignedText.plainBlocks(String(repeating: chunk, count: 10))
        #expect(few.count == 10)
        let source = String(repeating: chunk, count: 1_001)
        let isPlain = Self.isPlain(AlignedText.plainBlocks(source), source)
        #expect(isPlain)
    }

    @Test("X-aba64a1b07: a body at the limit is still formatted, and one over it keeps its links")
    func limitIsInclusive() {
        let atLimit = MarkdownDocument.drawnBlocks(from: String(repeating: "a\n\n", count: 1_000))
        #expect(atLimit.count == 1_000)

        let over = MarkdownDocument.drawnBlocks(from: "https://a.example/x\n\n" + String(repeating: "a\n\n", count: 1_000))
        guard case .paragraph(let text)? = over.first else {
            Issue.record("not a paragraph")
            return
        }
        #expect(over.count == 1)
        #expect(PlainText.links(in: text).map(\.url.absoluteString) == ["https://a.example/x"])
    }

    // MARK: - F-4d25c7af40: links as accessibility actions (#120)

    // THREAT-MODEL I18c
    @Test("F-4d25c7af40: a text offers its first 50 links as actions, not thousands")
    func linkActionsAreCapped() {
        let blocks = AlignedText.plainBlocks((0..<1_500).map { "https://a.example/\($0)" }.joined(separator: " "))
        guard case .paragraph(let text)? = blocks.first else {
            Issue.record("not a paragraph")
            return
        }
        #expect(PlainText.links(in: text).count == MarkdownDocument.maxLinks)
        let offered = LinkAccessibilityActions.offered(in: text)
        #expect(offered.count == 50)
        #expect(offered.first?.url.absoluteString == "https://a.example/0")
        #expect(offered.last?.url.absoluteString == "https://a.example/49")
    }

    // MARK: - #132: links in one body

    /// Every link the detail would offer for `blocks`, in reading order.
    private static func links(_ blocks: [MarkdownBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            switch block {
            case .heading(_, let text), .paragraph(let text), .aligned(let text):
                PlainText.links(in: text).map(\.url.absoluteString)
            case .code, .rule: []
            case .quote(let inner): links(inner)
            case .list(_, let items): items.flatMap { links($0.blocks) }
            case .table(let header, let rows):
                (header + rows.flatMap { $0 }).flatMap { PlainText.links(in: $0).map(\.url.absoluteString) }
            }
        }
    }

    // THREAT-MODEL I18c
    @Test("#132: a body keeps its first 1,000 links, and the words of the rest", arguments: [
        // One paragraph, then links spread over every kind of block.
        (0..<1_200).map { "[a](https://a.example/\($0))" }.joined(separator: " "),
        "# [h](https://a.example/0)\n\n> [q](https://a.example/1)\n\n- [l](https://a.example/2)\n\n"
            + "| [t](https://a.example/3) |\n|---|\n| [c](https://a.example/4) |\n\n"
            + (5..<1_200).map { "[a](https://a.example/\($0))" }.joined(separator: " "),
    ])
    func markdownLinksAreCapped(source: String) {
        let blocks = MarkdownDocument.drawnBlocks(from: source)
        #expect(Self.links(blocks) == (0..<1_000).map { "https://a.example/\($0)" })
        #expect(MarkdownDocument.plainText(blocks) == MarkdownDocument.plainText(MarkdownDocument.blocks(from: source)))
    }

    // THREAT-MODEL I18c
    @Test("#132: a plain body is held to the same limit, with columns or without", arguments: [" ", "\t"])
    func plainLinksAreCapped(separator: String) {
        let source = (0..<1_200).map { "https://a.example/\($0)\(separator)x" }.joined(separator: "\n")
        let blocks = AlignedText.plainBlocks(source)
        #expect(Self.links(blocks) == (0..<1_000).map { "https://a.example/\($0)" })
    }

    @Test("#132: a body at the limit keeps every link")
    func linkLimitIsInclusive() {
        let source = (0..<1_000).map { "[a](https://a.example/\($0))" }.joined(separator: " ")
        #expect(Self.links(MarkdownDocument.drawnBlocks(from: source)).count == 1_000)
    }
}
