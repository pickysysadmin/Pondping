//
//  PondpingMenuBarExtra.swift
//  Pondping
//

#if os(macOS)
import AppKit
import SwiftUI

/// The Mac's menu bar extra (#21): the unread count beside a bell, and a menu
/// of the newest unread messages. Turned on in Settings, off by default.
///
/// A menu rather than a window-style popover. A menu is a second way into
/// the one window, not a second reader with its own list and read state to
/// keep in step with Pane 2 (#16). Choosing a message opens it there.
struct PondpingMenuBarExtra: Scene {
    let environment: AppEnvironment

    var body: some Scene {
        // Two-way: ⌘-dragging the icon out of the menu bar turns the setting
        // off, the same as the toggle.
        MenuBarExtra(isInserted: Binding(
            get: { environment.settings.showsMenuBarExtra },
            set: { environment.settings.showsMenuBarExtra = $0 }
        )) {
            MenuBarMenu()
                .environment(environment)
        } label: {
            MenuBarLabel()
                .environment(environment)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// The bell, with the count beside it when there's something to read.
private struct MenuBarLabel: View {
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        let count = environment.menuBar.unreadCount
        HStack(spacing: 2) {
            Image(systemName: count > 0 ? "bell.badge" : "bell")
            if count > 0 {
                Text(count, format: .number)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 0 ? "\(AppInfo.name), \(count) unread" : AppInfo.name)
    }
}

private struct MenuBarMenu: View {
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        let model = environment.menuBar
        Section(Self.summary(model.unreadCount)) {
            ForEach(model.items) { item in
                Button {
                    environment.open(subscription: item.id.subscriptionID, messageID: item.id.ntfyID)
                } label: {
                    Text(item.headline)
                    Text(item.topic)
                }
            }
        }

        Divider()

        Button("Open \(AppInfo.name)") {
            MainWindow.show()
        }
        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit \(AppInfo.name)") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    /// The section's heading. Muted topics aren't counted (`MenuBarModel`).
    static func summary(_ count: Int) -> String {
        switch count {
        case 0: "No Unread Messages"
        case 1: "1 Unread Message"
        default: "\(count.formatted()) Unread Messages"
        }
    }
}
#endif
