//
//  MarkdownBacktrackingTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Bodies built to make bare-URL repair backtrack (#47, security finding
/// F-1034a3e996). The regex it used was quadratic in the length of a word, so
/// a publisher or a hostile server could hang the main actor, on every list
/// load, and run the notification extension out of time with one message.
/// `BareURL` replaced it with a linear scan; these tests hold it to the same
/// matches and to a time budget.
@Suite("Markdown bodies that made the bare-URL regex backtrack (#47)")
struct MarkdownBacktrackingTests {

    /// The regex `BareURL` replaced, kept here as the reference it has to
    /// agree with. Fine on the short strings below; quadratic on long ones.
    nonisolated(unsafe) private static let reference =
        /([A-Za-z0-9\\]??)((?:[A-Za-z][A-Za-z0-9+.\-]*:\/\/|[Ww][Ww][Ww]\\?\.)(?:\\<|[^\s<])*)/

    /// 64 KB words: the old regex took about 1.7 s for 8 KB on a Mac, so
    /// about two minutes here, against a few milliseconds now.
    nonisolated private static let length = 64 * 1024

    /// Each body is a different way into the backtracking: a long word after a
    /// `://` elsewhere in the run, a run of `www` with no dot, scheme
    /// characters with no `://`, and backslashes, which glue and escape.
    nonisolated private static let adversarialBodies: [String] = [
        "x:// " + String(repeating: "a", count: length),
        "www. " + String(repeating: "www", count: length / 3),
        "x:// " + String(repeating: "a.", count: length / 2),
        "x:// " + String(repeating: "a\\", count: length / 2),
        String(repeating: "a", count: length) + "://",
    ]

    @Test(
        "F-1034a3e996: an adversarial body renders, previews and links in time",
        .timeLimit(.minutes(1)),
        arguments: adversarialBodies.indices
    )
    func adversarialBodyIsLinear(index: Int) {
        let body = Self.adversarialBodies[index]
        let clock = ContinuousClock()
        let start = clock.now
        // The three ways a body is rendered: a list row's preview, the
        // detail view, and the notification extension, which skips linking.
        _ = MarkdownDocument.plainText(from: body)
        _ = MarkdownDocument.blocks(from: body)
        _ = MarkdownDocument.blocks(from: body, linkingURLs: false)
        let elapsed = clock.now - start
        // Generous for a Debug build on a hot simulator; the regex needed
        // minutes.
        #expect(elapsed < .seconds(3), "body \(index) took \(elapsed)")
    }

    @Test("F-1034a3e996: the scan finds exactly what the regex found")
    func scanMatchesRegex() {
        // Characters that matter to the pattern, plus graphemes that test
        // what a "character" is: CRLF, a decomposed é, non-ASCII spaces.
        let alphabet: [Character] = [
            "a", "W", "w", "x", "1", ":", "/", "/", ".", "\\", "<", " ", "-", "+", "_",
            "\n", "\t", "\r\n", "\u{00A0}", "\u{2028}", "é", "e\u{301}",
        ]
        var random = SeededRandom(seed: 47)
        for _ in 0..<20_000 {
            let length = Int.random(in: 0...16, using: &random)
            let string = String((0..<length).map { _ in alphabet.randomElement(using: &random)! })
            #expect(scan(string) == regex(string), "\(string.debugDescription)")
            #expect(BareURL.isWhole(string) == (string.wholeMatch(of: Self.reference) != nil), "\(string.debugDescription)")
        }
    }

    @Test("Real URLs are still found, glued ones flagged")
    func knownCases() {
        // A letter in front starts the scheme (`xhttp`), so only a digit or
        // a backslash glues one; anything in the class glues `www`.
        let string = "see https://a.example/x\\<y<z, xhttp://b 1http://c xwww.d www\\.e.org/f"
        let found = BareURL.all(in: string)
        #expect(found.map { String(string[$0.url]) } == [
            "https://a.example/x\\<y", "xhttp://b", "http://c", "www.d", "www\\.e.org/f",
        ])
        #expect(found.map(\.isGlued) == [false, false, true, true, false])
    }

    // MARK: Helpers

    /// Matches as UTF-8 offsets of the match, its URL's start and its end,
    /// so the two sides compare whatever index encoding each one uses.
    private func regex(_ string: String) -> [[Int]] {
        string.matches(of: Self.reference).map { match in
            offsets(string, match.range.lowerBound, match.output.2.startIndex, match.range.upperBound)
        }
    }

    private func scan(_ string: String) -> [[Int]] {
        BareURL.all(in: string).map { found in
            offsets(string, found.range.lowerBound, found.url.lowerBound, found.range.upperBound)
        }
    }

    private func offsets(_ string: String, _ indices: String.Index...) -> [Int] {
        indices.map { string.utf8.distance(from: string.startIndex, to: $0) }
    }
}

/// SplitMix64, so a failure names a string that the next run will produce
/// again.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
