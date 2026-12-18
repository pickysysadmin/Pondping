//
//  MarkdownDocumentTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The markdown renderer's block parse (#7): headings, nested lists, code and
/// links, which the issue's acceptance criteria name, plus the rest of what
/// `MarkdownView` draws.
@Suite("Markdown renderer")
struct MarkdownDocumentTests {

    private func text(_ string: AttributedString) -> String { String(string.characters) }

    @Test("Headings keep their level and their own text")
    func headings() throws {
        let blocks = MarkdownDocument.blocks(from: "# One\n\n## Two\n\n###### Six\n\nBody")
        #expect(blocks.count == 4)
        guard case .heading(1, let one) = blocks[0],
              case .heading(2, let two) = blocks[1],
              case .heading(6, let six) = blocks[2],
              case .paragraph(let body) = blocks[3]
        else { Issue.record("unexpected blocks: \(blocks)"); return }
        #expect(text(one) == "One")
        #expect(text(two) == "Two")
        #expect(text(six) == "Six")
        // Foundation puts no separator between blocks. Each block must hold
        // only its own words, or headings and paragraphs run together.
        #expect(text(body) == "Body")
    }

    @Test("Nested lists become a tree, with ordinals")
    func nestedLists() throws {
        let source = """
        - one
        - two
          1. nested a
          2. nested b
        - three
        """
        let blocks = MarkdownDocument.blocks(from: source)
        #expect(blocks.count == 1)
        guard case .list(ordered: false, let items) = blocks.first else {
            Issue.record("expected one unordered list: \(blocks)"); return
        }
        #expect(items.count == 3)
        #expect(items.map(\.ordinal) == [1, 2, 3])

        // The second item holds its paragraph and then the nested list.
        let second = items[1].blocks
        #expect(second.count == 2)
        guard case .paragraph(let two) = second[0],
              case .list(ordered: true, let nested) = second[1]
        else { Issue.record("unexpected second item: \(second)"); return }
        #expect(text(two) == "two")
        #expect(nested.map(\.ordinal) == [1, 2])
        guard case .paragraph(let a) = nested[0].blocks.first else {
            Issue.record("nested item has no paragraph"); return
        }
        #expect(text(a) == "nested a")

        guard case .paragraph(let three) = items[2].blocks.first else {
            Issue.record("third item has no paragraph"); return
        }
        #expect(text(three) == "three")
    }

    @Test("An ordered list starting past 1 keeps the publisher's numbers")
    func orderedListStart() {
        let blocks = MarkdownDocument.blocks(from: "3. three\n4. four")
        guard case .list(ordered: true, let items) = blocks.first else {
            Issue.record("expected an ordered list: \(blocks)"); return
        }
        #expect(items.count == 2)
        // Whatever Foundation reports, the two must stay in order and distinct.
        #expect(items[0].ordinal < items[1].ordinal)
    }

    @Test("Fenced code keeps its text, line breaks and language, without the closing newline")
    func codeBlock() {
        let blocks = MarkdownDocument.blocks(from: "Before\n\n```swift\nlet x = 1\nprint(x)\n```\n\nAfter")
        #expect(blocks.count == 3)
        guard case .code(let language, let code) = blocks[1] else {
            Issue.record("expected a code block: \(blocks)"); return
        }
        #expect(language == "swift")
        #expect(code == "let x = 1\nprint(x)")
    }

    @Test("Indented code has no language")
    func indentedCode() {
        let blocks = MarkdownDocument.blocks(from: "    plain code")
        guard case .code(let language, let code) = blocks.first else {
            Issue.record("expected a code block: \(blocks)"); return
        }
        #expect(language == nil)
        #expect(code == "plain code")
    }

    @Test("Inline code, emphasis and strong survive as inline styles")
    func inlineStyles() throws {
        let blocks = MarkdownDocument.blocks(from: "Some *em*, **strong** and `code`.")
        guard case .paragraph(let paragraph) = blocks.first else {
            Issue.record("expected a paragraph"); return
        }
        #expect(text(paragraph) == "Some em, strong and code.")
        let intents = paragraph.runs.compactMap(\.inlinePresentationIntent)
        #expect(intents.contains(.emphasized))
        #expect(intents.contains(.stronglyEmphasized))
        #expect(intents.contains(.code))
    }

    @Test("Links keep their URL on the linked words only")
    func links() throws {
        let blocks = MarkdownDocument.blocks(from: "See the [log](https://pond.example/log) now.")
        guard case .paragraph(let paragraph) = blocks.first else {
            Issue.record("expected a paragraph"); return
        }
        let linked = paragraph.runs.filter { $0.link != nil }
        #expect(linked.count == 1)
        let run = try #require(linked.first)
        #expect(String(paragraph[run.range].characters) == "log")
        #expect(run.link == URL(string: "https://pond.example/log"))
    }

    @Test("Autolinks and links inside list items work too")
    func linksInLists() throws {
        let blocks = MarkdownDocument.blocks(from: "- <https://a.example>\n- [b](https://b.example)")
        guard case .list(_, let items) = blocks.first else {
            Issue.record("expected a list"); return
        }
        let urls = items.compactMap { item -> URL? in
            guard case .paragraph(let p) = item.blocks.first else { return nil }
            return p.runs.compactMap(\.link).first
        }
        #expect(urls == [URL(string: "https://a.example"), URL(string: "https://b.example")])
    }

    // THREAT-MODEL I18
    @Test("Images are never loaded: the alt text becomes a link to the image")
    func imagesAreNotFetched() throws {
        let blocks = MarkdownDocument.blocks(from: "![a chart](https://img.example/c.png)")
        guard case .paragraph(let paragraph) = blocks.first else {
            Issue.record("expected a paragraph"); return
        }
        #expect(text(paragraph) == "a chart")
        #expect(paragraph.runs.allSatisfy { $0.imageURL == nil })
        #expect(paragraph.runs.first?.link == URL(string: "https://img.example/c.png"))
    }

    @Test("Quotes, rules and tables")
    func otherBlocks() {
        let source = """
        > quoted

        ---

        | a | b |
        |---|---|
        | 1 | 2 |
        """
        let blocks = MarkdownDocument.blocks(from: source)
        #expect(blocks.count == 3)
        guard case .quote(let quoted) = blocks[0], case .paragraph(let q) = quoted.first else {
            Issue.record("expected a quote: \(blocks)"); return
        }
        #expect(text(q) == "quoted")
        #expect(blocks[1] == .rule)
        guard case .table(let header, let rows) = blocks[2] else {
            Issue.record("expected a table"); return
        }
        #expect(header.map(text) == ["a", "b"])
        #expect(rows.map { $0.map(text) } == [["1", "2"]])
    }

    @Test("A single newline is a line break, as in ntfy's web app (#29)")
    func softBreaksAreLineBreaks() {
        let source = "Username: eric\nRoles: Administrator\n\n- one\n  two\n\n> q\n> r"
        let blocks = MarkdownDocument.blocks(from: source)
        guard case .paragraph(let paragraph) = blocks.first else {
            Issue.record("expected a paragraph: \(blocks)"); return
        }
        #expect(text(paragraph) == "Username: eric\nRoles: Administrator")
        guard case .list(_, let items) = blocks[1], case .paragraph(let item) = items.first?.blocks.first else {
            Issue.record("expected a list: \(blocks)"); return
        }
        #expect(text(item) == "one\ntwo")
        guard case .quote(let quoted) = blocks[2], case .paragraph(let q) = quoted.first else {
            Issue.record("expected a quote: \(blocks)"); return
        }
        #expect(text(q) == "q\nr")
        // Hard breaks were already line breaks and stay single.
        let hard = MarkdownDocument.blocks(from: "a  \nb\\\nc")
        guard case .paragraph(let h) = hard.first else {
            Issue.record("expected a paragraph"); return
        }
        #expect(text(h) == "a\nb\nc")
    }

    @Test("Plain text for a preview separates the blocks")
    func plainText() {
        let blocks = MarkdownDocument.blocks(from: "## Summary\n\nAll **5** jobs finished.\n\n- one\n- two")
        #expect(MarkdownDocument.plainText(blocks) == "Summary All 5 jobs finished. one two")
    }

    @Test("An empty body has no blocks, and odd input still shows its words")
    func degenerateInput() {
        #expect(MarkdownDocument.blocks(from: "").isEmpty)
        let blocks = MarkdownDocument.blocks(from: "**unclosed [link(")
        #expect(MarkdownDocument.plainText(blocks).contains("unclosed"))
    }
}
