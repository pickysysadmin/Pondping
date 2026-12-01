//
//  Typography.swift
//  Pondping
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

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

    /// The environment's Dynamic Type size, which the caller reads with
    /// `@Environment(\.dynamicTypeSize)`. The user's size is the size at
    /// Large, the default, and Dynamic Type scales it from there.
    ///
    /// **A text style behind every font on iOS** (#17). Until #17 this was a
    /// `@ScaledMetric` multiplier on `Font.system(size:)`, which scaled
    /// correctly but carries no text style, so the accessibility audit
    /// reported every list and detail font as "Dynamic Type partially
    /// unsupported". `UIFontMetrics` scales the same base size and tags the
    /// font with its style, which the audit accepts (checked by experiment).
    var dynamicTypeSize: DynamicTypeSize = .large

    static let `default` = ListTypography(fontSize: defaultFontSize, family: .system)

    private func font(_ offset: Double, _ weight: Font.Weight = .regular, style: Font.TextStyle) -> Font {
        scaled(size: fontSize + offset, weight: weight, design: family.design, style: style)
    }

    /// Metadata roles follow the user's size at a quarter of the rate, so the
    /// grey labels stay readable at the bottom of the range while the headline
    /// shrinks. A quarter because 0.25 is exact in binary, so the sizes are
    /// round numbers a test can compare against.
    private static let metadataSize: Double = defaultFontSize - 5
    private static let metadataRate: Double = 0.25

    private func metadataFont(_ weight: Font.Weight = .regular) -> Font {
        let size = Self.metadataSize + (fontSize - Self.defaultFontSize) * Self.metadataRate
        return scaled(size: size, weight: weight, design: family.design, style: .caption)
    }

    /// `size` at the Large Dynamic Type size, scaled to this one as `style`
    /// scales. The Mac has no Dynamic Type, so there it's `size` itself.
    private func scaled(size: Double, weight: Font.Weight, design: Font.Design, style: Font.TextStyle) -> Font {
        #if canImport(UIKit)
        var descriptor = UIFont.systemFont(ofSize: size, weight: Self.uiWeight(weight)).fontDescriptor
        if let systemDesign = Self.uiDesign(design), let designed = descriptor.withDesign(systemDesign) {
            descriptor = designed
        }
        let base = UIFont(descriptor: descriptor, size: size)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return Font(UIFontMetrics(forTextStyle: Self.uiStyle(style)).scaledFont(for: base, compatibleWith: traits))
        #else
        return .system(size: size, weight: weight, design: design)
        #endif
    }

    /// The selected topic's name, or "Unread", at the top of the list.
    var listTitle: Font { font(17, .bold, style: .largeTitle) }
    /// "38 unread" beneath the list title.
    var listSubtitle: Font { font(-2, style: .subheadline) }
    /// "TODAY", "MONDAY, JULY 13, 2026": date group headers.
    var dateHeader: Font { metadataFont(.semibold) }
    /// The topic name above a message title, in the Unread view.
    var messageSource: Font { metadataFont() }
    /// Arrival time, right-aligned on the message row.
    var messageTime: Font { metadataFont() }
    /// The message title in the list.
    var messageTitle: Font { font(3, style: .title3) }
    /// The body's first lines beneath a row's title (#7).
    var messagePreview: Font { font(-2, style: .subheadline) }
    /// Text tags and the priority label on a row (#7).
    var messageTag: Font { metadataFont(.medium) }

    // MARK: Message detail (#7)
    //
    // The detail builds its own `ListTypography` from the body's size and
    // family (`AppSettings.bodyTypography`, #9), so these roles follow that
    // setting, not the list's.

    /// The message's title at the top of the detail.
    var detailTitle: Font { font(7, .bold, style: .title2) }
    /// Body paragraphs, list items and table cells.
    var detailBody: Font { font(0, style: .body) }
    /// Code blocks: monospaced, a step down so a wide line wraps less.
    var detailCode: Font {
        scaled(size: fontSize - 2, weight: .regular, design: .monospaced, style: .callout)
    }

    /// Markdown headings: `#` is the size of the detail's title less one step,
    /// and each level after it a step smaller, down to body size and bold.
    func detailHeading(level: Int) -> Font {
        let offsets: [Double] = [6, 4, 2, 1, 0, 0]
        let index = min(max(level, 1), offsets.count) - 1
        let style: Font.TextStyle = switch index {
        case 0: .title2
        case 1, 2: .title3
        default: .headline
        }
        return font(offsets[index], level <= 2 ? .bold : .semibold, style: style)
    }
}

#if canImport(UIKit)
nonisolated extension ListTypography {
    fileprivate static func uiWeight(_ weight: Font.Weight) -> UIFont.Weight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }

    fileprivate static func uiDesign(_ design: Font.Design) -> UIFontDescriptor.SystemDesign? {
        switch design {
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        default: nil
        }
    }

    fileprivate static func uiStyle(_ style: Font.TextStyle) -> UIFont.TextStyle {
        switch style {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
}
#endif
