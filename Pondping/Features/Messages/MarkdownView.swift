//
//  MarkdownView.swift
//  Pondping
//

import SwiftUI

/// Draws a `MarkdownDocument` block tree with SwiftUI views (#7).
///
/// Inline styles (emphasis, strong, code, strikethrough, links) are drawn by
/// `Text` from the `AttributedString` each block carries. Links open through
/// the environment's `openURL`, so the system decides how a URL opens.
///
/// **Selection is per block.** `.textSelection(.enabled)` makes each `Text`
/// selectable, but SwiftUI can't extend one selection across separate views,
/// so a drag stops at a paragraph's edge. The detail's Copy button copies the
/// whole body for that reason.
struct MarkdownView: View {

    let blocks: [MarkdownBlock]
    let typography: ListTypography

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, typography: typography)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownBlockView: View {

    let block: MarkdownBlock
    let typography: ListTypography

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(text)
                .font(typography.detailHeading(level: level))
                .foregroundStyle(Palette.primaryText)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLinkActions(text)
                .padding(.top, level <= 2 ? Spacing.small : Spacing.tight)

        case .paragraph(let text):
            Text(text)
                .font(typography.detailBody)
                .foregroundStyle(Palette.primaryText)
                .accessibilityLinkActions(text)

        case .aligned(let text):
            // Columns: monospaced and sideways like code, so they line up and
            // don't wrap (#31), but without code's panel, because this is the
            // publisher's prose.
            ScrollView(.horizontal) {
                Text(text)
                    .font(typography.detailCode)
                    .foregroundStyle(Palette.primaryText)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLinkActions(text)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .code(_, let text):
            // Scrolls sideways rather than wrapping, because wrapped code
            // reads as different code.
            ScrollView(.horizontal) {
                Text(text)
                    .font(typography.detailCode)
                    .foregroundStyle(Palette.primaryText)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(Spacing.medium)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.selection, in: .rect(cornerRadius: Metrics.cornerRadius * 2))

        case .quote(let blocks):
            HStack(alignment: .top, spacing: Spacing.medium) {
                Rectangle()
                    .fill(Palette.separator)
                    .frame(width: 3)
                MarkdownView(blocks: blocks, typography: typography)
                    .foregroundStyle(Palette.secondaryText)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: Spacing.tight) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                        Text(ordered ? "\(item.ordinal)." : "•")
                            .font(typography.detailBody)
                            .foregroundStyle(Palette.secondaryText)
                            .monospacedDigit()
                            .accessibilityHidden(!ordered)
                        MarkdownView(blocks: item.blocks, typography: typography)
                    }
                }
            }

        case .rule:
            Rectangle()
                .fill(Palette.separator)
                .frame(height: 1)
                .accessibilityHidden(true)

        case .table(let header, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: Spacing.large, verticalSpacing: Spacing.small) {
                    if !header.isEmpty {
                        GridRow {
                            ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                                Text(cell).font(typography.detailBody.weight(.semibold))
                                    .accessibilityLinkActions(cell)
                            }
                        }
                        Divider()
                    }
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(cell).font(typography.detailBody)
                                    .accessibilityLinkActions(cell)
                            }
                        }
                    }
                }
                .foregroundStyle(Palette.primaryText)
            }
        }
    }
}
