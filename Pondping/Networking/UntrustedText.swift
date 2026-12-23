//
//  UntrustedText.swift
//  Pondping
//

import Foundation

/// A short name somebody else chose: an action's label, an attachment's name,
/// a topic's name from a link or an account (#115).
///
/// **Why a type.** The same finding came back for one field after another
/// (#86, #93, #98), because each was cleaned on its own and a field nobody had
/// thought of was shown raw. This can only be made by cleaning, and nothing
/// keeps the raw value, so a field declared as one can't be shown raw.
///
/// It's one line, with no control characters or ones that reorder the text
/// around them (`invoice<U+202E>fdp.html` reads as `invoicelmth.pdf`, #93), and
/// bounded in characters and in Unicode scalars.
///
/// Not for message titles, bodies and tags, which are the publisher's own text
/// and shown as sent, nor for a host: see `URL.shownHost`.
nonisolated struct ForeignName: Sendable, Hashable, CustomStringConvertible {

    /// Shown on one or two lines, so nothing past this would be read anyway.
    static let maxLength = 128

    /// For a file's name. Past what a file system allows, so a real one keeps
    /// its extension, which decides how the file is opened.
    static let maxFileNameLength = 256

    /// The bound in Unicode scalars, because one `Character` can hold any
    /// number of combining marks (#86). Room for 128 joined emoji such as a
    /// family of four, which is 7 scalars.
    static let maxScalars = 1024

    /// The cleaned name. Never empty, unless made from an empty literal.
    let text: String

    var description: String { text }

    /// Nil when nothing visible is left, so each caller says what it shows
    /// instead.
    ///
    /// It stops reading at `maxScalars`, since a label can be 1 MiB.
    init?(_ raw: String?, maxLength: Int = Self.maxLength) {
        guard let raw else { return nil }
        var scalars = String.UnicodeScalarView()
        var count = 0
        for scalar in raw.unicodeScalars where !Self.reordersText(scalar) {
            let isBreak = scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar)
            let clean = isBreak ? " " : scalar
            if count == 0, CharacterSet.whitespaces.contains(clean) { continue }
            scalars.append(clean)
            count += 1
            if count == Self.maxScalars { break }
        }
        let cut = String(String(scalars).prefix(maxLength)).trimmingCharacters(in: .whitespaces)
        // Zero-width spaces alone would be a blank button. Checked after the
        // cut, so what's shown has something in it.
        guard cut.unicodeScalars.contains(where: {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
        }) else { return nil }
        text = cut
    }

    /// The embeddings and overrides (U+202A to U+202E) and the isolates
    /// (U+2066 to U+2069).
    ///
    /// The plain direction marks (U+200E, U+200F and U+061C) stay. Arabic and
    /// Hebrew names use them, and they don't override the order of letters.
    private static func reordersText(_ scalar: Unicode.Scalar) -> Bool {
        ("\u{202A}"..."\u{202E}").contains(scalar) || ("\u{2066}"..."\u{2069}").contains(scalar)
    }
}

/// For the app's own fallbacks, such as "attachment". Cleaned like any other.
nonisolated extension ForeignName: ExpressibleByStringLiteral {
    init(stringLiteral value: String) {
        self = Self(value) ?? Self(empty: ())
    }

    private init(empty: Void) { text = "" }
}

nonisolated extension URL {
    /// The host as the reader is asked about it, or nil without one: escapes
    /// stay visible, and an international name is in its `xn--…` form (#98,
    /// X-28eae8b5fc, X-8557839191).
    ///
    /// The one way to show a host (`scripts/check-decisions.sh`). The reader
    /// decides by it, so unlike a `ForeignName` nothing is removed or cut.
    /// Decoded, a publisher's `nas.local%0A%0A.evil.example` showed a host the
    /// reader knows and pushed the real one out of view.
    var shownHost: String? {
        guard let host = URLComponents(url: self, resolvingAgainstBaseURL: true)?.encodedHost ?? host(),
              !host.isEmpty else { return nil }
        return host
    }
}
