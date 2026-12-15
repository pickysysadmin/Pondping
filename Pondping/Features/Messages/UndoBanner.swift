//
//  UndoBanner.swift
//  Pondping
//

import SwiftUI

/// "Message deleted · Undo", while a delete can still be undone (#42).
///
/// Just above the message list's bottom bar, in the same inset
/// (`MessageListView`), as Mail and Photos put theirs, where a thumb already
/// is after a swipe. As an overlay it covered the bar's search field. It goes when `MessageDeleter` closes the
/// window, so it never offers an undo that would do nothing. VoiceOver hears
/// it as it appears, since it shows up away from where the reader was.
struct UndoBanner: View {

    @Environment(AppEnvironment.self) private var environment
    /// A shake asked to undo the last delete (`ShakeGesture`).
    @State private var offersShakeUndo = false

    var body: some View {
        Group {
            if let undoable = environment.deleter.undoable {
                banner(undoable)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: environment.deleter.undoable)
        .onChange(of: environment.deleter.undoable) { _, undoable in
            guard let undoable else {
                // The window closed while the shake's question was up: an
                // Undo now would do nothing, so the question goes too.
                offersShakeUndo = false
                return
            }
            AccessibilityNotification.Announcement(Self.text(for: undoable)).post()
        }
        // The system's question, in its words, only while there's something
        // to undo: a shake with nothing to undo does nothing, as elsewhere.
        .task {
            for await _ in NotificationCenter.default.notifications(named: ShakeGesture.notification) {
                if environment.deleter.undoable != nil { offersShakeUndo = true }
            }
        }
        .alert(
            environment.deleter.undoable?.count ?? 1 == 1 ? "Undo Delete Message" : "Undo Delete Messages",
            isPresented: $offersShakeUndo
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Undo") {
                Task { await environment.deleter.undo() }
            }
        }
    }

    private func banner(_ undoable: MessageDeleter.Undoable) -> some View {
        HStack(spacing: Spacing.large) {
            Text(Self.text(for: undoable))
                .foregroundStyle(Palette.primaryText)
                .accessibilityIdentifier("undo.message")
            Button("Undo") {
                Task { await environment.deleter.undo() }
            }
            .fontWeight(.semibold)
            .tint(Palette.accent)
            .accessibilityIdentifier("undo.button")
        }
        .padding(.horizontal, Spacing.large)
        .padding(.vertical, Spacing.medium)
        .frame(minHeight: Metrics.tapTarget)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, Spacing.large)
        .padding(.horizontal, Spacing.large)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("undo.banner")
    }

    static func text(for undoable: MessageDeleter.Undoable) -> String {
        undoable.count == 1
            ? String(localized: "Message deleted")
            : String(localized: "\(undoable.count) messages deleted")
    }
}
