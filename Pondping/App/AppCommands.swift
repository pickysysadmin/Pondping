//
//  AppCommands.swift
//  Pondping
//

import SwiftUI

// MARK: - Focused actions (#16)

/// What the main window can do from the menu bar, published by `RootView`.
///
/// Closures rather than bindings, so each view keeps its own state (the one
/// sheet slot, `path`, the confirmation dialogs) and the menu only asks. A
/// nil closure is a disabled menu item. Scene values, not plain focused
/// values: the menu should work whatever has focus inside the window, and go
/// grey while Settings is the key window.
struct WindowActions {
    var subscribe: (() -> Void)?
    var addServer: () -> Void
    /// Pops the detail. Nil when nothing is open.
    var goBack: (() -> Void)?
    /// Open the next or previous message in the list's order (down and up).
    var nextMessage: (() -> Void)?
    var previousMessage: (() -> Void)?
}

/// Pane 2's list, published by `MessageListView`.
struct MessageListActions {
    /// Asks for the same confirmation as the bar's button. Nil with nothing
    /// unread.
    var markAllRead: (() -> Void)?
    var isUnreadOnly: Bool
    var setUnreadOnly: (Bool) -> Void
    var find: () -> Void
}

/// The open message, published by `MessageDetailView`.
struct MessageActions {
    var isRead: Bool
    var toggleRead: () -> Void
    /// Deletes the message, with an undo (#42).
    var delete: () -> Void
    var copy: () -> Void
    /// The publisher's click URL. Nil when there isn't one.
    var openLink: (() -> Void)?
}

/// The topic selected in the sidebar, published by `SubscriptionSidebarView`.
/// Everything its context menu does, because a context menu is the one part
/// of the sidebar a keyboard can't reach (#16's "every action").
struct TopicActions {
    var title: String
    var host: String
    /// Marks the topic read, with no confirmation (#62). Nil with nothing
    /// unread.
    var markAllRead: (() -> Void)?
    var rename: () -> Void
    var retention: Binding<MessageRetention?>
    var defaultRetentionTitle: String
    var isMuted: Bool
    /// Mutes an unmuted topic and unmutes a muted one (#40).
    var toggleMute: () -> Void
    /// Nil in a build without the entitlement (#15).
    var criticalAlerts: Binding<Bool>?
    var criticalAlertsDisabled: Bool
    var unsubscribe: () -> Void
    var removeServer: () -> Void
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
    @Entry var messageListActions: MessageListActions?
    @Entry var messageActions: MessageActions?
    @Entry var topicActions: TopicActions?
}

// MARK: - Menu bar

/// The Mac's menu bar (#16). Every action on screen has an item here, so it
/// can be reached from the keyboard with ⌃F2 or Help's search as well as its
/// shortcut.
///
/// **No single-key shortcuts in the menu.** A menu item's key equivalent
/// fires before the focused text field sees the key, so a `j` here would
/// stop the search field from taking a "j". j, k and Space are handled by
/// the views with `onKeyPress` instead, which a text field gets first.
///
/// Shortcuts follow Mail and NetNewsWire where they have one: ⇧⌘U to mark
/// read or unread, ⌘K to mark all as read, ⇧⌘H to hide read messages.
struct PondpingCommands: Commands {

    let environment: AppEnvironment

    @FocusedValue(\.windowActions) private var window
    @FocusedValue(\.messageListActions) private var list
    @FocusedValue(\.messageActions) private var message
    @FocusedValue(\.topicActions) private var topic
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some Commands {
        #if os(macOS)
        let _ = MainWindow.opener = openWindow
        #endif
        // One window (#16), so no New Window. Its ⌘N goes to Subscribe, the
        // thing a reader makes most.
        CommandGroup(replacing: .newItem) {
            Button("Subscribe to Topic…") { window?.subscribe?() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(window?.subscribe == nil)
            Button("Add Server…") { window?.addServer() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(window == nil)
        }

        // Find in Pane 2's own search field. In place of the standard Find
        // submenu, whose items go to an `NSTextFinder` this app doesn't have.
        #if os(macOS)
        // The way back to the window after ⌘W (#16, #36). SwiftUI doesn't
        // list a `Window` scene in the Window menu on macOS 27, open or
        // closed, so the menu had no way back; the UI test only passed by
        // clicking  ▸ Recent Items ▸ Pondping. ⌘0 as in Mail's Message
        // Viewer and Messages.
        CommandGroup(before: .windowArrangement) {
            Button(AppInfo.name) { MainWindow.show() }
                .keyboardShortcut("0", modifiers: .command)
            Divider()
        }
        #endif

        CommandGroup(replacing: .textEditing) {
            Button("Find…") { list?.find() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(list == nil)
        }

        CommandGroup(before: .toolbar) {
            Button("Refresh") {
                Task { await environment.sync.refresh() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(environment.sync.isRefreshing)

            Toggle("Hide Read Messages", isOn: Binding(
                get: { list?.isUnreadOnly ?? false },
                set: { list?.setUnreadOnly($0) }
            ))
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(list == nil)

            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { window?.goBack?() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(window?.goBack == nil)
            Divider()
            // ⌥⌘ rather than ⌘ alone: ⌘↓ and ⌘↑ already jump to the end
            // and start of a list or text. J, K and the arrows do the same
            // inside Pane 2.
            Button("Next Message") { window?.nextMessage?() }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(window?.nextMessage == nil)
            Button("Previous Message") { window?.previousMessage?() }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(window?.previousMessage == nil)
        }

        CommandMenu("Message") {
            Button(message?.isRead == false ? "Mark as Read" : "Mark as Unread") {
                message?.toggleRead()
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(message == nil)
            Button("Mark All as Read…") { list?.markAllRead?() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(list?.markAllRead == nil)
            Divider()
            Button("Copy Message") { message?.copy() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(message == nil)
            Button("Open Link") { message?.openLink?() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(message?.openLink == nil)
            Divider()
            // No key equivalent (#42). ⌘⌫ here would beat the search field's
            // own ⌘⌫, and a plain ⌫ would beat every text field's backspace.
            // The open message takes a plain ⌫ itself, while it has focus
            // (`MessageDetailView`). Edit ▸ Undo (⌘Z) takes it back.
            Button("Delete") { message?.delete() }
                .disabled(message == nil)
        }

        CommandMenu("Topic") {
            topicMenu
        }
    }

    /// The topic's context menu, item for item.
    ///
    /// Mark All as Read has no shortcut (#62). ⌘K is the list's, which asks
    /// first; this one doesn't, because a touch-and-hold or right-click is
    /// deliberate. A key combination is easy to hit by mistake, so a shortcut
    /// would make the one without a confirmation the easier to reach.
    @ViewBuilder
    private var topicMenu: some View {
        Button("Mark All as Read") { topic?.markAllRead?() }
            .disabled(topic?.markAllRead == nil)
        Divider()
        Button("Rename…") { topic?.rename() }
            .disabled(topic == nil)
        if let topic {
            Picker("Delete Messages After", selection: topic.retention) {
                Text("Default (\(topic.defaultRetentionTitle))")
                    .tag(MessageRetention?.none)
                ForEach(MessageRetention.allCases) { retention in
                    Text(retention.title).tag(MessageRetention?.some(retention))
                }
            }
            Button(SubscriptionSidebarView.muteTitle(isMuted: topic.isMuted)) { topic.toggleMute() }
            if let criticalAlerts = topic.criticalAlerts {
                Toggle("Critical Alerts", isOn: criticalAlerts)
                    .disabled(topic.criticalAlertsDisabled)
            }
        }
        Divider()
        // No ⌘⌫: a menu's key equivalent comes before the search field's
        // own ⌘⌫ (delete to the start of the line), and this one confirms
        // an unsubscribe.
        Button("Unsubscribe…") { topic?.unsubscribe() }
            .disabled(topic == nil)
        Button(topic.map { "Remove \($0.host)…" } ?? "Remove Server…") { topic?.removeServer() }
            .disabled(topic == nil)
    }
}
