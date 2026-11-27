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

    // MARK: Text

    /// Message titles, topic names.
    static let primaryText = Color.adaptive(
        light: Color(red: 0.05, green: 0.05, blue: 0.05),
        dark: Color(red: 0.93, green: 0.93, blue: 0.93)
    )

    /// Server hosts, timestamps, unread counts.
    static let secondaryText = Color.adaptive(
        light: Color(red: 0.45, green: 0.45, blue: 0.47),
        dark: Color(red: 0.58, green: 0.58, blue: 0.60)
    )

    /// Date group headers in the message list.
    static let tertiaryText = Color.adaptive(
        light: Color(red: 0.60, green: 0.60, blue: 0.62),
        dark: Color(red: 0.45, green: 0.45, blue: 0.47)
    )

    // MARK: Accents

    /// Links in message bodies, active filter state.
    static let accent = Color.adaptive(
        light: Color(red: 0.85, green: 0.25, blue: 0.15),
        dark: Color(red: 0.93, green: 0.35, blue: 0.25)
    )

    /// ntfy priority 5 and 4 on a message (#7). The system's red and orange,
    /// which already adapt to dark mode and Increase Contrast, so the badge
    /// reads as a warning rather than as the accent.
    static let urgent = Color.red
    static let high = Color.orange

    /// Hairlines between date groups.
    static let separator = Color.adaptive(
        light: Color(red: 0.85, green: 0.85, blue: 0.87),
        dark: Color(red: 0.20, green: 0.20, blue: 0.21)
    )
}
