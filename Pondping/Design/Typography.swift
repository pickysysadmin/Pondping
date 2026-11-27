//
//  Typography.swift
//  Pondping
//

import SwiftUI

/// A font family the user can pick (#9). Copied from Pondscroll's
/// `AppFontFamily` (#5).
///
/// System families only, so there are no bundled fonts to license, ship or
/// keep in step with Dynamic Type. Pondscroll also maps each case to a CSS
/// stack for its reader's web view. Pondping renders message bodies natively
/// (#7), so that half is left out until something needs it.
nonisolated enum AppFontFamily: String, CaseIterable, Identifiable, Sendable {
    case system
    case serif
    case rounded
    case monospaced

    var id: String { rawValue }

    /// Short enough for a segmented picker on an iPhone.
    var displayName: String {
        switch self {
        case .system: "System"
        case .serif: "Serif"
        case .rounded: "Rounded"
        case .monospaced: "Mono"
        }
    }

    var design: Font.Design {
        switch self {
        case .system: .default
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        }
    }
}

/// Type scale for app chrome the user doesn't configure: the sidebar.
///
/// All roles are built from `Font.system` with a text style, so Dynamic Type
/// scaling comes for free. The message list's scale is user configurable and
/// lives in `ListTypography` below.
nonisolated enum Typography {

    // MARK: Sidebar (Pane 1)

    /// "Pondping" at the top of the sidebar. Pondscroll shows its one server's
    /// host here. Pondping can have several servers, so they get section
    /// headers instead and this is the app's own title (#5).
    static let appTitle = Font.system(.largeTitle, weight: .bold)
    /// "2 servers" beneath the title, and the failure banner.
    static let serverStatus = Font.system(.subheadline)
    /// The big "Unread" row.
    static let sidebarSection = Font.system(.title3, weight: .semibold)
    /// A server's host, heading its subscriptions.
    static let serverName = Font.system(.subheadline, weight: .semibold)
    /// Topic names, or their local rename.
    static let topicName = Font.system(.body)
    /// Unread counts, right-aligned.
    static let unreadCount = Font.system(.body)
    /// The letter in a topic's monogram tile.
    static let monogram = Font.system(.caption, weight: .semibold)
}

// MARK: - Message list (Pane 2)

/// The message list's type scale, derived from the size and family the user
/// chooses (#9). The detail uses it too, from the body's own pair. Copied
/// from Pondscroll's `ListTypography` (#5).
///
/// **Offsets from the base, not multiples of it.** The default scale is the
/// one the text styles give (body 17, title3 20, subheadline 15, caption 12),
/// so each role is that distance from the base and keeps it at every size.
/// Scaling by ratio would take the list title from 34 to 56 at the top of the
/// range and swamp the rows it heads.
nonisolated struct ListTypography: Equatable, Sendable {

    /// The base the offsets are measured from, and where the metadata rate is
    /// anchored. Equal to `AppSettings.defaultFontSize`, the size the user
    /// starts at (#9).
    static let defaultFontSize: Double = 17

    var fontSize: Double
    var family: AppFontFamily

    /// Dynamic Type's multiplier for this environment, which the caller reads
    /// with `@ScaledMetric`. A `Font.system(size:)` ignores Dynamic Type, so
    /// folding the scale in here keeps the accessibility sizes working on a
    /// pane with a size setting of its own.
    var dynamicTypeScale: Double = 1

    static let `default` = ListTypography(fontSize: defaultFontSize, family: .system)

    private func font(_ offset: Double, _ weight: Font.Weight = .regular) -> Font {
        .system(size: (fontSize + offset) * dynamicTypeScale, weight: weight, design: family.design)
    }

    /// Metadata roles follow the user's size at a quarter of the rate, so the
    /// grey labels stay readable at the bottom of the range while the headline
    /// shrinks. A quarter because 0.25 is exact in binary, so the sizes are
    /// round numbers a test can compare against.
    private static let metadataSize: Double = defaultFontSize - 5
    private static let metadataRate: Double = 0.25

    private func metadataFont(_ weight: Font.Weight = .regular) -> Font {
        let size = Self.metadataSize + (fontSize - Self.defaultFontSize) * Self.metadataRate
        return .system(size: size * dynamicTypeScale, weight: weight, design: family.design)
    }

    /// The selected topic's name, or "Unread", at the top of the list.
    var listTitle: Font { font(17, .bold) }
    /// "38 unread" beneath the list title.
    var listSubtitle: Font { font(-2) }
    /// "TODAY", "MONDAY, JULY 13, 2026": date group headers.
    var dateHeader: Font { metadataFont(.semibold) }
    /// The topic name above a message title, in the Unread view.
    var messageSource: Font { metadataFont() }
    /// Arrival time, right-aligned on the message row.
    var messageTime: Font { metadataFont() }
    /// The message title in the list.
    var messageTitle: Font { font(3) }
    /// The body's first lines beneath a row's title (#7).
    var messagePreview: Font { font(-2) }
    /// Text tags and the priority label on a row (#7).
    var messageTag: Font { metadataFont(.medium) }

    // MARK: Message detail (#7)
    //
    // The detail builds its own `ListTypography` from the body's size and
    // family (`AppSettings.bodyTypography`, #9), so these roles follow that
    // setting, not the list's.

    /// The message's title at the top of the detail.
    var detailTitle: Font { font(7, .bold) }
    /// Body paragraphs, list items and table cells.
    var detailBody: Font { font(0) }
    /// Code blocks: monospaced, a step down so a wide line wraps less.
    var detailCode: Font {
        .system(size: (fontSize - 2) * dynamicTypeScale, design: .monospaced)
    }

    /// Markdown headings: `#` is the size of the detail's title less one step,
    /// and each level after it a step smaller, down to body size and bold.
    func detailHeading(level: Int) -> Font {
        let offsets: [Double] = [6, 4, 2, 1, 0, 0]
        let index = min(max(level, 1), offsets.count) - 1
        return font(offsets[index], level <= 2 ? .bold : .semibold)
    }
}
