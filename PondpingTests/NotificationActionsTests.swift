//
//  NotificationActionsTests.swift
//  PondpingTests
//

import Foundation
import Testing
import UserNotifications
@testable import Pondping

/// Notification buttons and what a response asks for (#13).
@Suite("Notification actions")
struct NotificationActionsTests {

    static let open = NtfyAction(kind: .view, label: "Open", url: "https://example.com/a")
    static let logs = NtfyAction(kind: .view, label: "Logs", url: "https://example.com/logs")
    static let restart = NtfyAction(kind: .http, label: "Restart", url: "https://example.com/restart")
    static let copy = NtfyAction(kind: .copy, label: "Copy", value: "x")

    // THREAT-MODEL I12
    @Test("Only view actions with a URL get a button, three at most, in order")
    func viewActions() {
        let noURL = NtfyAction(kind: .view, label: "Broken")
        let fourth = NtfyAction(kind: .view, label: "Four", url: "https://example.com/4")
        let actions = [Self.restart, Self.open, noURL, Self.copy, Self.logs, Self.open, fourth]
        #expect(NotificationActions.viewActions(actions).map(\.label) == ["Open", "Logs", "Open"])
    }

    @Test("No view actions means the plain category")
    func plainCategory() {
        #expect(NotificationActions.categoryIdentifier(for: []) == NotificationActions.messageCategory)
        #expect(NotificationActions.categoryIdentifier(for: [Self.restart, Self.copy]) == NotificationActions.messageCategory)
    }

    @Test("The same labels share a category; different labels don't")
    func categoryPerLabels() {
        let a = NotificationActions.categoryIdentifier(for: [Self.open])
        let sameLabelOtherURL = NtfyAction(kind: .view, label: "Open", url: "https://other.example/")
        #expect(a == NotificationActions.categoryIdentifier(for: [sameLabelOtherURL]))
        #expect(a != NotificationActions.categoryIdentifier(for: [Self.logs]))
        #expect(a.hasPrefix(NotificationActions.actionsCategoryPrefix))
        // Label boundaries count.
        let ab = [NtfyAction(kind: .view, label: "a b", url: "https://x/"), NtfyAction(kind: .view, label: "c", url: "https://x/")]
        let bc = [NtfyAction(kind: .view, label: "a", url: "https://x/"), NtfyAction(kind: .view, label: "b c", url: "https://x/")]
        #expect(NotificationActions.categoryIdentifier(for: ab) != NotificationActions.categoryIdentifier(for: bc))
    }

    /// Labels were joined with U+001F, which a label published as JSON can
    /// hold, so one topic's buttons could stand in for another's (#107).
    // THREAT-MODEL I12
    @Test("F-7e210942ac, F-29b435cc80: no label can imitate the boundary between two", arguments: [
        (["Open\u{1F}Acknowledge"], ["Open", "Acknowledge"]),
        (["A\u{1F}B", "C"], ["A", "B", "C"]),
        (["A\u{1F}B", "C"], ["A", "B\u{1F}C"]),
        // The same for the lengths that replaced the separator.
        (["A1:B"], ["A", "B"]),
        (["1:A", "B"], ["1", "A1:B"]),
    ])
    func F_7e210942ac_labelBoundaries(_ one: [String], _ other: [String]) {
        func identifier(_ labels: [String]) -> String {
            NotificationActions.categoryIdentifier(for: labels.map {
                NtfyAction(kind: .view, label: $0, url: "https://example.com/")
            })
        }
        #expect(identifier(one) != identifier(other))
    }

    // THREAT-MODEL I12
    @Test("A category has Mark as Read in the background, then the view actions in front")
    func categoryButtons() {
        let category = NotificationActions.category(identifier: "x", viewLabels: ["Open", "Logs"])
        #expect(category.actions.map(\.identifier) == ["pondping.markRead", "pondping.view.0", "pondping.view.1"])
        #expect(category.actions.map(\.title) == ["Mark as Read", "Open", "Logs"])
        #expect(!category.actions[0].options.contains(.foreground))
        #expect(category.actions[1].options.contains(.foreground))
    }

    // THREAT-MODEL I20
    @Test("Responses map back to what they ask for")
    func responses() {
        #expect(NotificationActions.response(actionIdentifier: UNNotificationDefaultActionIdentifier) == .open)
        #expect(NotificationActions.response(actionIdentifier: "pondping.markRead") == .markRead)
        #expect(NotificationActions.response(actionIdentifier: "pondping.view.2") == .view(index: 2))
        #expect(NotificationActions.response(actionIdentifier: "pondping.view.3") == nil)
        #expect(NotificationActions.response(actionIdentifier: "pondping.view.x") == nil)
        #expect(NotificationActions.response(actionIdentifier: UNNotificationDismissActionIdentifier) == nil)
    }

    @Test("Merging keeps other apps' categories and caps Pondping's")
    func merging() {
        var existing: Set<UNNotificationCategory> = [NotificationActions.baseCategory]
        for index in 0..<(NotificationActions.maxActionCategories + 5) {
            existing.insert(NotificationActions.category(identifier: NotificationActions.actionsCategoryPrefix + "\(index)", viewLabels: ["A"]))
        }
        let new = NotificationActions.category(identifier: NotificationActions.actionsCategoryPrefix + "new", viewLabels: ["B"])
        let merged = NotificationActions.merging(new, into: existing)
        let actionCategories = merged.filter { $0.identifier.hasPrefix(NotificationActions.actionsCategoryPrefix) }
        #expect(actionCategories.count == NotificationActions.maxActionCategories)
        #expect(merged.contains { $0.identifier == "pondping.message.actions.new" })
        #expect(merged.contains { $0.identifier == NotificationActions.messageCategory })
    }

    @Test("The rewritten notification carries its category")
    func contentCategory() {
        let subscription = PushSample.subscription()
        let message = PushSample.message(subscriptionID: subscription.id, actions: [Self.open, Self.restart])
        let content = PushNotificationContent(message: message, subscription: subscription, badge: nil, emojiTable: [:])
        #expect(content.viewActionLabels == ["Open"])
        #expect(content.categoryIdentifier == NotificationActions.categoryIdentifier(for: [Self.open]))
        let applied = UNMutableNotificationContent()
        content.apply(to: applied)
        #expect(applied.categoryIdentifier == content.categoryIdentifier)
    }

    // MARK: - Router

    // THREAT-MODEL I20
    @Test("A tap, a button, and a push that kept the generic text become events")
    func routerEvents() {
        let subscriptionID = UUID()
        let ids: [AnyHashable: Any] = [
            PushNotificationContent.UserInfoKey.subscriptionID: subscriptionID.uuidString,
            PushNotificationContent.UserInfoKey.messageID: "abcDEF123456",
        ]
        let id = MessageID(subscriptionID: subscriptionID, ntfyID: "abcDEF123456")
        #expect(NotificationRouter.event(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: ids) == .open(id))
        #expect(NotificationRouter.event(actionIdentifier: "pondping.markRead", userInfo: ids) == .markRead(id))
        #expect(NotificationRouter.event(actionIdentifier: "pondping.view.1", userInfo: ids) == .view(id, index: 1))

        let hash = String(repeating: "a", count: 64)
        let generic = PushSample.userInfo(hash: hash)
        #expect(NotificationRouter.event(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: generic) == .openHash(hash))
        #expect(NotificationRouter.event(actionIdentifier: "pondping.markRead", userInfo: generic) == nil)
        #expect(NotificationRouter.event(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: [:]) == nil)
    }
}
