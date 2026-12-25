//
//  Palette.swift
//  Pondping
//

import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension Color {
    /// Builds a color that resolves differently in light and dark appearance.
    ///
    /// SwiftUI has no cross-platform initializer for this, so it goes through the
    /// platform color type. Everything else in the app should use the semantic
    /// names in `Palette` rather than calling this directly.
    nonisolated static func adaptive(light: Color, dark: Color) -> Color {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? NSColor(dark) : NSColor(light)
        })
        #else
        light
        #endif
    }
}

/// Semantic colors for the app. Copied from Pondscroll (#5).
///
/// Named by role, not by value, so the whole app re-themes from this one file.
/// Values approximate Reeder Classic's near-black dark appearance rather than
/// the system's lighter grays.
nonisolated enum Palette {

    // MARK: Surfaces

    /// Behind the message list and detail.
    static let background = Color.adaptive(
        light: Color(red: 1.00, green: 1.00, blue: 1.00),
        dark: Color(red: 0.09, green: 0.09, blue: 0.09)
    )

    /// Behind the subscription sidebar. Slightly offset from `background` so the split
    /// is legible without a divider.
    static let sidebarBackground = Color.adaptive(
        light: Color(red: 0.96, green: 0.96, blue: 0.97),
        dark: Color(red: 0.07, green: 0.07, blue: 0.07)
    )

    /// Fill for the selected row in either list.
    static let selection = Color.adaptive(
        light: Color(red: 0.90, green: 0.90, blue: 0.92),
        dark: Color(red: 0.16, green: 0.16, blue: 0.17)
    )

    /// Fill for the focused sidebar row on the iPad and the Mac (#143). The
    /// system's own fill is too light for white text: 3.8:1 on the iPad in light
    /// mode and 2.6:1 in dark, and 4.0:1 on the Mac in dark. White is 5.4:1 on the
    /// iPad's here. The Mac's follows the reader's accent color, as the system's
    /// does: it's the darker shade AppKit puts under a selected row's text.
    #if os(macOS)
    static let focusedSelection = Color(nsColor: .selectedContentBackgroundColor)
    #else
    static let focusedSelection = Color(red: 0.00, green: 0.40, blue: 0.85)
    #endif

    // MARK: Text

    /// Message titles, topic names.
    static let primaryText = Color.adaptive(
        light: Color(red: 0.05, green: 0.05, blue: 0.05),
        dark: Color(red: 0.93, green: 0.93, blue: 0.93)
    )

    /// Server hosts, timestamps, unread counts.
    ///
    /// **Every text color here clears 4.5:1** on `background`, `sidebarBackground`
    /// and `selection` (#17): WCAG AA for body text, which is what Xcode's
    /// accessibility audit checks. Pondscroll's 0.45 grey was 4.3:1 on the
    /// sidebar, and its tertiary grey 2.9:1 on white.
    static let secondaryText = Color.adaptive(
        light: Color(red: 0.38, green: 0.38, blue: 0.40),
        dark: Color(red: 0.58, green: 0.58, blue: 0.60)
    )

    /// Date group headers in the message list. Barely lighter than
    /// `secondaryText` in light mode and the same in dark: the 4.5:1 floor
    /// leaves no room for a third grey, so the headers lean on their
    /// weight and capitals instead (#17).
    static let tertiaryText = Color.adaptive(
        light: Color(red: 0.40, green: 0.40, blue: 0.42),
        dark: Color(red: 0.58, green: 0.58, blue: 0.60)
    )

    // MARK: Accents

    /// Links in message bodies, active filter state, and the tint of every
    /// button. Pondscroll's light red was 4.4:1 on white; this one is 5.9:1, so a
    /// sheet's Cancel and Done pass the audit (#17).
    static let accent = Color.adaptive(
        light: Color(red: 0.74, green: 0.18, blue: 0.10),
        dark: Color(red: 0.96, green: 0.42, blue: 0.32)
    )

    /// ntfy priority 5 and 4 on a message (#7): a red and an orange, so the
    /// badge reads as a warning rather than as the accent.
    ///
    /// Not the system's `.red` and `.orange` any more (#17). The badge is a
    /// caption-sized glyph, and those are 3.6:1 and 2.2:1 on white, which the
    /// accessibility audit failed. These clear 4.5:1 on the background and on
    /// the sticky row's `selection`.
    static let urgent = Color.adaptive(
        light: Color(red: 0.80, green: 0.10, blue: 0.08),
        dark: Color(red: 1.00, green: 0.42, blue: 0.38)
    )
    static let high = Color.adaptive(
        light: Color(red: 0.60, green: 0.29, blue: 0.00),
        dark: Color(red: 1.00, green: 0.62, blue: 0.04)
    )

    /// Hairlines between date groups.
    static let separator = Color.adaptive(
        light: Color(red: 0.85, green: 0.85, blue: 0.87),
        dark: Color(red: 0.20, green: 0.20, blue: 0.21)
    )
}

/// A color for text and icons on a sidebar row, which changes to one readable on
/// `Palette.focusedSelection` while the row is the focused selection (#143). The
/// palette's own colors are fixed, so the unread count was 1.2:1 to 1.6:1 there.
/// On the grey selection of a sidebar without focus, they stay.
///
/// A `ShapeStyle` rather than a view reading `backgroundProminence`: the list sets
/// that inside each row, so the sidebar's own environment never has it.
nonisolated struct SidebarRowStyle: ShapeStyle {
    let color: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        guard environment.backgroundProminence == .increased else { return color }
        return Self.readable(on: Palette.focusedSelection.resolve(in: environment))
    }

    /// White where it reaches 4.5:1, as on blue, and black elsewhere. On the Mac
    /// the fill is the reader's accent color, and white on yellow is 2.1:1. One of
    /// the two always reaches 4.5:1, whatever the color.
    static func readable(on fill: Color.Resolved) -> Color {
        // WCAG's relative luminance, which is defined on linear components.
        let luminance = 0.2126 * fill.linearRed + 0.7152 * fill.linearGreen + 0.0722 * fill.linearBlue
        return 1.05 / (luminance + 0.05) >= 4.5 ? .white : .black
    }
}
