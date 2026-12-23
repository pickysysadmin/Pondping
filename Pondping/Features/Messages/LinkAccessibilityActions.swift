//
//  LinkAccessibilityActions.swift
//  Pondping
//

import SwiftUI

/// One "Open …" accessibility action per link in a message body's text, on
/// the Mac (#22).
///
/// SwiftUI draws a link inside a `Text` as an `AXLink` with no actions on
/// macOS. VoiceOver read "See the log." as plain words, never said "link",
/// and VO-Space on it did nothing, so a link in a message body couldn't be
/// opened at all. With these the text says "actions available", and
/// VO-Command-Space lists the links. iOS needs none: its rotor reaches links
/// in a `Text`.
struct LinkAccessibilityActions: ViewModifier {

    let text: AttributedString

    /// The most links one text offers as actions (#120, F-4d25c7af40).
    ///
    /// SwiftUI builds an action for each when VoiceOver reads the text, on
    /// the main thread: 4,000, which fit in a 32 KB body, took about 0.9 s on
    /// a Mac. Nobody steps through a list of thousands either. The rest of
    /// the links still show, and Copy Message has them all.
    static let maxLinks = 50

    /// The links in `text` that get an action, in reading order.
    static func offered(in text: AttributedString) -> [(title: String, url: URL)] {
        Array(PlainText.links(in: text).prefix(maxLinks))
    }

    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        #if os(macOS)
        let links = Self.offered(in: text)
        content.accessibilityActions {
            ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                Button("Open \(link.title)") { openURL(link.url) } // tap-rule: a button
            }
        }
        #else
        content
        #endif
    }
}

extension View {
    /// See `LinkAccessibilityActions`.
    func accessibilityLinkActions(_ text: AttributedString) -> some View {
        modifier(LinkAccessibilityActions(text: text))
    }
}
