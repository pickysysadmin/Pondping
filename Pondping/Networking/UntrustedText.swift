//
//  UntrustedText.swift
//  Pondping
//

import Foundation

nonisolated extension String {
    /// Without the characters that reorder the text around them: the
    /// embeddings and overrides (U+202A to U+202E) and the isolates (U+2066
    /// to U+2069).
    ///
    /// For a short name somebody else chose, which the reader takes at its
    /// word (#93). `invoice<U+202E>fdp.html` reads as `invoicelmth.pdf`, and
    /// an action's label could garble the host shown after it.
    ///
    /// The plain direction marks (U+200E, U+200F and U+061C) stay. Arabic and
    /// Hebrew names use them, and they don't override the order of letters.
    /// Message titles and bodies don't go through this: they're the
    /// publisher's own text, and shown as sent.
    var removingBidiControls: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { scalar in
            !("\u{202A}"..."\u{202E}").contains(scalar) && !("\u{2066}"..."\u{2069}").contains(scalar)
        }))
    }
}
