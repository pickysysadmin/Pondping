//
//  TypographyControls.swift
//  Pondping
//

import SwiftUI

/// Which of the two type settings a set of controls adjusts (#9).
nonisolated enum TypographyTarget: String, Sendable {
    /// Pane 2's rows, from the list's bar.
    case list
    /// The detail, from its toolbar.
    case body

    var title: String {
        switch self {
        case .list: "Message List"
        case .body: "Message Text"
        }
    }
}

/// Size, family and reset for one type setting. Pondscroll's
/// `typographyControls` (list and reader), made one view so the list's
/// popover, the detail's popover and Settings can't drift apart: same
/// controls, same order, different storage.
///
/// Identifiers are `type.<target>.<control>`, so a UI test can tell the two
/// sets apart when Settings shows both.
struct TypographyControls: View {

    @Environment(AppEnvironment.self) private var environment

    let target: TypographyTarget
    /// Off in Settings, where the section header already names the setting.
    var showsTitle = true

    var body: some View {
        @Bindable var settings = environment.settings
        let size = target == .list ? settings.listFontSize : settings.bodyFontSize
        let sizeText = "\(Int(size.rounded()))"

        VStack(alignment: .leading, spacing: Spacing.medium) {
            if showsTitle {
                Text(target.title)
                    .font(.headline)
                    .foregroundStyle(Palette.primaryText)
            }

            HStack {
                Text("Text Size")
                    .foregroundStyle(Palette.primaryText)
                Spacer(minLength: Spacing.large)
                Button {
                    target == .list ? settings.decreaseListFontSize() : settings.decreaseBodyFontSize()
                } label: {
                    Image(systemName: "textformat.size.smaller")
                        .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .disabled(target == .list ? !settings.canDecreaseListFontSize : !settings.canDecreaseBodyFontSize)
                .accessibilityLabel("Smaller text")
                .accessibilityIdentifier("type.\(target.rawValue).smaller")

                Text(sizeText)
                    .monospacedDigit()
                    .frame(minWidth: 28)
                    .foregroundStyle(Palette.secondaryText)
                    // "Font size", not "Text size": the Mac's audit flagged a
                    // label that repeats its role, "text" (#17).
                    .accessibilityLabel("Font size \(sizeText)")
                    .accessibilityValue(sizeText)
                    .accessibilityIdentifier("type.\(target.rawValue).size")

                Button {
                    target == .list ? settings.increaseListFontSize() : settings.increaseBodyFontSize()
                } label: {
                    Image(systemName: "textformat.size.larger")
                        .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .disabled(target == .list ? !settings.canIncreaseListFontSize : !settings.canIncreaseBodyFontSize)
                .accessibilityLabel("Larger text")
                .accessibilityIdentifier("type.\(target.rawValue).larger")
            }

            Picker("Font", selection: target == .list ? $settings.listFontFamily : $settings.bodyFontFamily) {
                ForEach(AppFontFamily.allCases) { family in
                    Text(family.displayName).tag(family)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityIdentifier("type.\(target.rawValue).family")

            Button("Reset to Defaults") {
                target == .list ? settings.resetListTypography() : settings.resetBodyTypography()
            }
            .buttonStyle(.borderless)
            .disabled(target == .list ? settings.isListTypographyDefault : settings.isBodyTypographyDefault)
            .accessibilityIdentifier("type.\(target.rawValue).reset")
        }
        // The controls are chrome, not content: they keep the system's type
        // scale whatever the text they set is at.
        .font(.body)
    }
}

/// The "AA" button: opens `TypographyControls` in a popover (#9).
///
/// `presentationCompactAdaptation(.popover)` because an iPhone otherwise turns
/// the popover into a sheet, which covers the text it's restyling, and the
/// point of a quick adjustment is to watch it change (Pondscroll).
struct TypographyButton: View {

    let target: TypographyTarget
    let identifier: String

    @State private var isShowing = false

    var body: some View {
        Button {
            isShowing = true
        } label: {
            Image(systemName: "textformat.size")
                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.secondaryText)
        .accessibilityLabel("Text options")
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $isShowing) {
            TypographyControls(target: target)
                .padding(Spacing.large)
                .frame(minWidth: 300)
                .presentationCompactAdaptation(.popover)
        }
    }
}
