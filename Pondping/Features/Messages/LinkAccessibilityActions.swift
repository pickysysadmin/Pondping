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

    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        #if os(macOS)
        let links = PlainText.links(in: text)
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
