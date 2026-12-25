//
//  AlignedText.swift
//  Pondping
//

import Foundation

/// Text laid out in columns with tabs or runs of spaces (#31).
///
/// **Why.** Monitoring tools that turn a web page or an HTML email into text
/// keep its table as whitespace: ChangeDetection.io sends
/// `(changed)\tDecember 1, 2026\tDownload`, and its diffs pad with spaces. In a
/// proportional font that wraps, the columns land anywhere. Drawn in monospace
/// with tabs expanded, and scrolling sideways instead of wrapping, they line up
/// as the publisher saw them.
///
/// **The test is deliberately narrow.** Two lines or more must each have a tab,
/// or three spaces in a row, *between* words. Indentation and trailing spaces
/// don't count, and neither does the two spaces some people type after a full
/// stop, so ordinary prose keeps its font.
nonisolated enum AlignedText {

    /// Where tabs stop, in columns: the terminal default.
    static let tabWidth = 8

    static func isAligned(_ text: String) -> Bool {
        var aligned = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.trimmingCharacters(in: .whitespaces)
            if words.contains("\t") || words.contains("   ") {
                aligned += 1
                if aligned >= 2 { return true }
            }
        }
        return false
    }

    /// `text` with each tab replaced by the spaces that reach the next tab
    /// stop, so the columns hold in a monospaced font. `Text` draws a tab as a
    /// fixed gap from wherever the line has got to, which doesn't. A run's
    /// attributes, links included, carry over to the spaces that replace it.
    static func expandingTabs(_ text: AttributedString) -> AttributedString {
        guard text.characters.contains("\t") else { return text }
        var result = AttributedString()
        var column = 0
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.characters.index(after: index)
            let character = text.characters[index]
            if character == "\t" {
                result.append(text[start..<index])
                let count = tabWidth - column % tabWidth
                var spaces = AttributedString(String(repeating: " ", count: count))
                if let attributes = text[index..<next].runs.first?.attributes {
                    spaces.setAttributes(attributes)
                }
                result.append(spaces)
                column += count
                start = next
            } else {
                column = character.isNewline ? 0 : column + 1
            }
            index = next
        }
        result.append(text[start..<text.endIndex])
        return result
    }

    /// A plain (not `text/markdown`) body as blocks (#31). A body with no
    /// columns stays one paragraph, drawn exactly as before. One with columns
    /// is split at its blank lines, so only the aligned parts go monospaced
    /// and the prose around them keeps its font. One with too many chunks to
    /// lay out stays one paragraph too (#104). Links past
    /// `MarkdownDocument.maxLinks` are plain words (#132).
    static func plainBlocks(_ body: String) -> [MarkdownBlock] {
        guard isAligned(body) else { return MarkdownDocument.limitingLinks([.paragraph(PlainText.linkified(body))]) }
        let chunks: [MarkdownBlock] = body
            .split(separator: /\n[ \t]*\n/)
            .map { String($0).trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
            .map { chunk in
                let text = PlainText.linkified(chunk)
                return isAligned(chunk) ? .aligned(expandingTabs(text)) : .paragraph(text)
            }
        return MarkdownDocument.limitingLinks(MarkdownDocument.drawable(chunks, source: body))
    }
}
