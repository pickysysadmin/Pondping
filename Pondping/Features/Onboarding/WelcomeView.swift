//
//  WelcomeView.swift
//  Pondping
//

import SwiftUI

/// The first launch's welcome (#13): what Pondping is, what stays on the
/// device, and a way into Add Server.
///
/// Notification permission is asked when this closes, not at launch, so the
/// system prompt comes after the reader knows what the notifications are for.
/// The welcome is shown once, whichever button closes it, and swiping it away
/// is disabled so the permission request can't be skipped by accident.
struct WelcomeView: View {

    /// Called with true for Add Your Server, false for Not Now.
    let finish: (_ addsServer: Bool) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Text("Welcome to \(AppInfo.name)")
                            .font(Typography.appTitle)
                            .foregroundStyle(Palette.primaryText)
                            .accessibilityAddTraits(.isHeader)
                        Text("Notifications from your own ntfy server, kept to read like a feed: unread counts, a marker where you left off, and comfortable type.")
                            .foregroundStyle(Palette.secondaryText)
                    }

                    VStack(alignment: .leading, spacing: Spacing.large) {
                        ForEach(Self.points, id: \.title) { point in
                            Label {
                                VStack(alignment: .leading, spacing: Spacing.tight) {
                                    Text(point.title).font(.headline)
                                    Text(point.detail)
                                        .font(.callout)
                                        .foregroundStyle(Palette.secondaryText)
                                }
                            } icon: {
                                Image(systemName: point.symbol)
                                    .foregroundStyle(Palette.accent)
                                    .frame(width: Metrics.tapTarget * 0.6)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .padding(Spacing.section)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
                // On the content, not the scroll view: there it reached the
                // inset's buttons too and replaced their identifiers.
                .accessibilityIdentifier("welcome.root")
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: Spacing.small) {
                    Button {
                        finish(true)
                    } label: {
                        Text("Add Your Server").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome.addServer")

                    Button("Not Now") { finish(false) }
                        .accessibilityIdentifier("welcome.notNow")
                }
                .padding(Spacing.large)
                .frame(maxWidth: 560)
                .background(.bar)
            }
        }
        .interactiveDismissDisabled()
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    struct Point {
        let symbol: String
        let title: String
        let detail: String
    }

    /// The privacy model in plain words (#13). Kept to what's true of every
    /// server: what the relay sees is spelled out in Push Setup.
    static let points = [
        Point(
            symbol: "iphone",
            title: "Your messages stay on this device",
            detail: "Pondping keeps what it fetches here. No account, no iCloud sync, and no analytics."
        ),
        Point(
            symbol: "server.rack",
            title: "Fetched from your server",
            detail: "Every message comes straight from your ntfy server, with your sign-in, over its own connection."
        ),
        Point(
            symbol: "bolt.shield",
            title: "Instant push without the content",
            detail: "Your server tells the Pondping relay that something arrived, using a fingerprint of the topic and a message ID. The relay wakes this device and never sees the message."
        ),
        Point(
            symbol: "bell.badge",
            title: "Notifications next",
            detail: "Pondping will ask to send notifications, so pushes can show up while it's closed."
        ),
    ]
}

#Preview {
    WelcomeView { _ in }
}
