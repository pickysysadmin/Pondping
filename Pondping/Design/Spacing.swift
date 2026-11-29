//
//  Spacing.swift
//  Pondping
//

import CoreGraphics

/// Layout constants, on a 4pt grid. Copied from Pondscroll (#5).
///
/// Used instead of literals so density can be tuned in one place.
nonisolated enum Spacing {
    /// Between tightly related elements, e.g. a topic name and its icon.
    static let tight: CGFloat = 4
    /// Between elements within a row.
    static let small: CGFloat = 8
    /// Between rows.
    static let medium: CGFloat = 12
    /// Row insets from the edge of a pane.
    static let large: CGFloat = 16
    /// Between date groups in the message list; the indent under a server.
    static let section: CGFloat = 24
}

/// Fixed sizes that recur across panes.
nonisolated enum Metrics {
    /// Topic icon in the sidebar and message rows.
    static let faviconSize: CGFloat = 20
    /// Corner radius on topic icons and selection fills.
    static let cornerRadius: CGFloat = 4
    /// Minimum hit target for bar buttons.
    static let tapTarget: CGFloat = 44
    /// Sidebar width on iPad and Mac, roughly 30% of a typical split.
    static let sidebarIdealWidth: CGFloat = 280
    static let sidebarMinWidth: CGFloat = 220
    static let sidebarMaxWidth: CGFloat = 400
    /// Pane 2's narrowest on the Mac (#16): the bottom bar's four controls
    /// and a two-line headline still fit.
    static let messageColumnMinWidth: CGFloat = 380
}
