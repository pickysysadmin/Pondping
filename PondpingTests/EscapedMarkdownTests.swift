//
//  EscapedMarkdownTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Bodies the way Apprise sends them (#31): plain text made into markdown by
/// escaping every syntax character, so the text should come back exactly as
/// it was written. And bodies laid out in columns.
///
/// The fixtures are sanitized copies of ChangeDetection.io messages that came
/// through Apprise. Real feeds stay out of the repo.
@Suite("Escaped markdown and aligned text")
struct EscapedMarkdownTests {

    private func text(_ string: AttributedString) -> String { String(string.characters) }

    /// Apprise's `text_to_markdown` (apprise/conversion/format.py): every
    /// CommonMark syntax character escaped, and `&` only before an entity.
    private func appriseEscaped(_ plain: String) -> String {
        plain.replacing(/([\\_*\[\]()~`<>#+=|{}.!-]|&(?=#?[0-9A-Za-z]{1,32};))/) { "\\" + $0.output.1 }
    }

    private func paragraph(_ source: String) throws -> AttributedString {
        let blocks = MarkdownDocument.blocks(from: source)
        guard blocks.count == 1, case .paragraph(let paragraph) = blocks[0] else {
            Issue.record("expected one paragraph: \(blocks)")
            return AttributedString()
        }
        return paragraph
    }

    private func linked(_ text: AttributedString) -> [String: URL] {
        Dictionary(PlainText.links(in: text).map { ($0.title, $0.url) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Bare URLs

    @Test("An escaped bare URL comes back without backslashes, and linked")
    func escapedURL() throws {
        let body = try paragraph("https://www\\.example\\.com/download\\-version\\.html had a change\\.")
        #expect(text(body) == "https://www.example.com/download-version.html had a change.")
        #expect(linked(body) == [
            "https://www.example.com/download-version.html": URL(string: "https://www.example.com/download-version.html")!,
        ])
    }

    /// Foundation links these itself, with the backslash percent-encoded.
    @Test("A host without a dot is repaired too, and its link fixed")
    func dotlessHost() throws {
        let body = try paragraph("see http://nas:8080/ui\\-x\\.html now")
        #expect(text(body) == "see http://nas:8080/ui-x.html now")
        #expect(linked(body)["http://nas:8080/ui-x.html"] == URL(string: "http://nas:8080/ui-x.html"))
    }

    @Test("An escaped www address keeps its text and gains its link")
    func escapedWWW() throws {
        let body = try paragraph("www\\.example\\.org/a\\-b")
        #expect(text(body) == "www.example.org/a-b")
        #expect(linked(body)["www.example.org/a-b"]?.host() == "www.example.org")
    }

    @Test("Every character Apprise escapes comes back in a URL, a word and a line")
    func everyEscapedCharacter() throws {
        for character in "\\_*[]()~`<>#+=|{}.!-&" {
            for plain in [
                "https://example.org/a\(character)b",
                "see http://example.org:8080/p?q=1\(character)2#f now",
                "word\(character)word and \(character)\(character)\(character)",
            ] {
                let blocks = MarkdownDocument.blocks(from: appriseEscaped(plain))
                #expect(MarkdownDocument.plainText(blocks) == plain, "\(plain)")
            }
        }
    }

    @Test("Code keeps its backslashes, and a publisher's link is left alone")
    func codeAndLinksUntouched() throws {
        let code = try paragraph("`https://example\\.org/a\\-b`")
        #expect(text(code) == "https://example\\.org/a\\-b")
        #expect(linked(code).isEmpty)

        let link = try paragraph("[the docs](https://example.org/a-b)")
        #expect(text(link) == "the docs")
        #expect(linked(link) == ["the docs": URL(string: "https://example.org/a-b")!])
    }

    @Test("An image without alt text shows its URL, not a box")
    func emptyAltImage() throws {
        let body = try paragraph("![](https://img.example/c.png)")
        #expect(text(body) == "https://img.example/c.png")
        #expect(body.runs.allSatisfy { $0.imageURL == nil })
    }

    // MARK: Columns

    @Test("A ChangeDetection diff in tabbed columns lines up in one aligned block")
    func tabbedDiff() throws {
        let source = appriseEscaped("""
        https://example.org/download.html had a change.
        ---
        (changed)\tDecember 1, 2026\tDownload
        (into)\tRelease Notes\tDownload
        ---
        """)
        let blocks = MarkdownDocument.blocks(from: source)
        guard blocks.count == 1, case .aligned(let aligned) = blocks[0] else {
            Issue.record("expected one aligned block: \(blocks)"); return
        }
        let lines = text(aligned).split(separator: "\n").map(String.init)
        #expect(lines == [
            "https://example.org/download.html had a change.",
            "---",
            "(changed)       December 1, 2026        Download",
            "(into)  Release Notes   Download",
            "---",
        ])
        #expect(linked(aligned)["https://example.org/download.html"] != nil)
    }

    @Test("Columns of spaces are aligned too, prose with two spaces after a stop isn't")
    func spacedColumnsAndProse() throws {
        let spaced = MarkdownDocument.blocks(from: appriseEscaped("""
        (changed)   * Alice Example MIT
        (into)   * Alice Example MIT, RESI
        """))
        guard case .aligned(let aligned) = spaced.first else {
            Issue.record("expected an aligned block: \(spaced)"); return
        }
        #expect(text(aligned) == "(changed)   * Alice Example MIT\n(into)   * Alice Example MIT, RESI")

        let prose = MarkdownDocument.blocks(from: "One sentence.  Another.\nA third.  A fourth.\n   indented")
        guard case .paragraph = prose.first else {
            Issue.record("prose shouldn't be aligned: \(prose)"); return
        }
    }

    @Test("Tabs expand to the next stop of eight, keeping a link on the text")
    func tabExpansion() {
        var linked = AttributedString("ab\tc")
        linked.link = URL(string: "https://example.org")
        let expanded = AlignedText.expandingTabs(linked + AttributedString("\n\tx\t\ty"))
        #expect(String(expanded.characters) == "ab      c\n        x               y")
        #expect(PlainText.links(in: expanded).first?.title == "ab      c")
    }

    @Test("A plain body stays one paragraph unless it has columns, then only they go monospaced")
    func plainBlocks() throws {
        let prose = "Backup finished.\n\nSee https://example.org/run/1 for details."
        let one = AlignedText.plainBlocks(prose)
        guard one.count == 1, case .paragraph(let paragraph) = one[0] else {
            Issue.record("expected one paragraph: \(one)"); return
        }
        #expect(text(paragraph) == prose)
        #expect(linked(paragraph)["https://example.org/run/1"] != nil)

        let mixed = AlignedText.plainBlocks("Summary of the run.\n\nName\tStatus\nBASIL-01\tFailed\n\nDone.")
        #expect(mixed.count == 3)
        guard case .paragraph(let first) = mixed[0],
              case .aligned(let table) = mixed[1],
              case .paragraph(let last) = mixed[2]
        else { Issue.record("unexpected blocks: \(mixed)"); return }
        #expect(text(first) == "Summary of the run.")
        #expect(text(table) == "Name    Status\nBASIL-01        Failed")
        #expect(text(last) == "Done.")
    }
}
