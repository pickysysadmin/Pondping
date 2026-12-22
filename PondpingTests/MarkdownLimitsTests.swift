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

    /// The slowest start of a body found for a row: the parser's deepest list, and two
    /// runs for every two bytes after it (#92).
    private static let slowBody = String(repeating: "- ", count: 98) + String(repeating: "a\n", count: 16_000)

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
        let limit = MarkdownDocument.maxQuoteMarkers
        #expect(!MarkdownDocument.quotesTooDeep("\u{FEFF}" + String(repeating: ">", count: limit) + " x"))
        #expect(MarkdownDocument.quotesTooDeep("\u{FEFF}" + String(repeating: ">", count: limit + 1) + " x"))
        #expect(MarkdownDocument.quotesTooDeep("\u{FEFF}- " + String(repeating: ">", count: limit + 1) + " x"))
        let source = "\u{FEFF}" + String(repeating: ">", count: 16_000) + " word"
        let isPlain = Self.isPlain(MarkdownDocument.blocks(from: source), source)
        #expect(isPlain)
    }

    /// What `quotesTooDeep` relies on. If this fails, the parser has changed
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
}
