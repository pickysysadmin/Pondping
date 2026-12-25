//
//  HTTPActionSheet.swift
//  Pondping
//

import SwiftUI

/// Asks before an `http` action is sent (#7, #122): what the publisher wrote
/// first, then where the request goes, then **Send Request**.
///
/// **Why the app's own sheet.** It was a system confirmation dialog, a narrow
/// popover that pins its buttons: at the largest text size it showed the
/// beginning of a long host above **Send Request**, and the end, which says
/// whose it is, was scrolled out of view.
///
/// **The order is the guarantee** (`docs/notes/73-foreign-names.md`).
/// Everything is in one scroll view, the button last and the destination
/// directly above it, so whenever the button can be tapped the end of the
/// destination is on screen. Don't pin the button in a bar, and don't put
/// anything between the two.
///
/// **A press that moves the sheet isn't a tap.** The button sits where a
/// reader scrolls, and a finger that rests on it for a tenth of a second,
/// slides and lifts counted as a tap, though the sheet moved under it (seen on
/// iOS 27.3). The system cancels that only where the sheet can still scroll.
///
/// **On the Mac, the second click of a double click isn't one either** (#129):
/// see `ArrivingClicksIgnored`.
struct HTTPActionSheet: View {

    let request: HTTPActionRequest
    /// The reader tapped **Send Request**.
    let send: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// Anything but still: under a finger, coasting or settling.
    @State private var isScrolling = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    quoted("Path", Text(verbatim: request.shownPath).monospaced())
                        .accessibilityIdentifier("httpAction.path")
                    quoted("Button label", Text(verbatim: request.label.text))
                        .accessibilityIdentifier("httpAction.label")

                    VStack(alignment: .leading, spacing: Spacing.medium) {
                        VStack(alignment: .leading, spacing: Spacing.tight) {
                            Text("Sends a \(request.method) request to")
                                .font(.subheadline)
                                .foregroundStyle(Palette.secondaryText)
                            // Drawn so that a port that wraps stays whole,
                            // and read out as it is (#134).
                            Text(verbatim: WebOrigin.breakingBeforePort(request.destination))
                                .accessibilityLabel(Text(verbatim: request.destination))
                                .font(.headline)
                                .foregroundStyle(Palette.primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // One stop for VoiceOver, a sentence: a bare host on
                        // its own fails the accessibility audit as unreadable.
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("httpAction.destination")
                        // No default action: Return mustn't send by accident.
                        Button {
                            if !isScrolling { send() }
                        } label: {
                            Text("Send Request")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .ignoresArrivingClicks()
                        .accessibilityIdentifier("detail.action.confirm")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.large)
            }
            .onScrollPhaseChange { _, phase in isScrolling = phase != .idle }
            .background(Palette.background)
            .navigationTitle("Confirm Request")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("detail.action.cancel")
                }
            }
        }
        .tint(Palette.accent)
        #if os(macOS)
        .frame(width: 440, height: 400)
        #endif
    }

    /// Words the publisher chose, under the app's name for them and in a box
    /// of their own, so they can't be read as the app's.
    private func quoted(_ name: LocalizedStringKey, _ words: Text) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            Text(name)
                .font(.subheadline)
                .foregroundStyle(Palette.secondaryText)
            words
                .font(.body)
                .foregroundStyle(Palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.medium)
                .background(Palette.selection, in: .rect(cornerRadius: Spacing.small))
        }
        // One stop for VoiceOver: the name, then the words.
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// For a button that does something the reader hasn't agreed to yet, on a
    /// sheet that a message can open: Send Request (#129), and what adds or
    /// contacts a server or subscribes on the sheets a link opens (#135), and
    /// on the import step that follows Add (#138). Mac
    /// only: iOS drops those touches itself.
    func ignoresArrivingClicks() -> some View {
        #if os(macOS)
        modifier(ArrivingClicksIgnored())
        #else
        self
        #endif
    }
}

#if os(macOS)
/// Keeps a button from taking a click until its sheet has settled and a double
/// click that began on what opened the sheet must be over (#129). Applied
/// through `ignoresArrivingClicks`.
///
/// The Mac holds a click made while a sheet arrives and delivers it once it's
/// there, so an ordinary double click, 0.12 s from press to press, sent the
/// request. iOS drops those touches itself
/// (`docs/notes/56-http-action-confirmation.md`).
///
/// **Hit testing, not `disabled` or a check in the action.** A press that
/// starts too early never reaches the button, so letting go of it later does
/// nothing. VoiceOver, Switch Control and the keyboard don't click, so they
/// aren't held up. The button is dimmed meanwhile, because the reader can set
/// a double-click interval of several seconds.
struct ArrivingClicksIgnored: ViewModifier {

    /// Longer than the sheet takes to arrive: 0.34 s on macOS 27.3. Added to
    /// the interval, which can be set shorter than the animation.
    static let arrival: TimeInterval = 0.4

    @State private var takesClicks = false

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(takesClicks)
            .opacity(takesClicks ? 1 : 0.5)
            .task {
                // network-rule: the reader's own system setting and a constant, nothing from a server.
                let wait = Duration.seconds(Self.arrival + NSEvent.doubleClickInterval)
                // Cancelled only when the sheet has gone.
                guard (try? await Task.sleep(for: wait)) != nil else { return }
                takesClicks = true
            }
    }
}
#endif
