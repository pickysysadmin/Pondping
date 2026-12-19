//
//  RetentionTests.swift
//  PondpingUITests
//

import XCTest

/// Retention (#11) against the fixture. Each topic's oldest quarter is read,
/// and messages are two hours apart, so "Backups" (24 messages, the oldest
/// six read, 36 to 46 hours old) loses six to a one-day setting, and
/// "home-alerts-k9" (12, three read, under a day old) loses none.
nonisolated final class RetentionTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// A Usage by Topic row's accessibility label (title, host, summary). The
    /// row sets it itself, so both platforms report the same text. `text`, not
    /// `label`: as static text (#22) the Mac reports it as the value.
    @MainActor
    private static func summary(_ topic: String, in app: XCUIApplication) -> String {
        XCTAssertTrue(UITest.scrollTo("settings.usage.topic.\(topic)", in: app), "Usage by Topic should list \(topic)")
        return UITest.element("settings.usage.topic.\(topic)", in: app).text
    }

    /// The Usage by Topic summaries for the two topics, read from its own
    /// page (#63), which it opens from Settings and leaves again.
    @MainActor
    private func usage(in app: XCUIApplication) -> (backups: String, home: String) {
        XCTAssertTrue(UITest.openUsageByTopic(in: app), "Usage by Topic should open from Settings")
        let counts = (Self.summary("Backups", in: app), Self.summary("home-alerts-k9", in: app))
        XCTAssertTrue(UITest.leaveUsageByTopic(in: app), "Back should return to Settings")
        return counts
    }

    /// The pickers apply when Settings closes, and Delete All Read Now takes
    /// every read message whatever its age.
    @MainActor
    func testRetentionPrunesOnCloseAndDeleteAllRead() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app))
        for identifier in [
            "settings.retention.messages",
            "settings.retention.attachments",
            "settings.retention.keepsUnread",
            "settings.usage.deleteRead",
        ] {
            XCTAssertTrue(UITest.scrollTo(identifier, in: app), "\(identifier) should be in Settings")
        }
        var counts = usage(in: app)
        XCTAssertTrue(counts.backups.contains("24 messages"), counts.backups)
        XCTAssertTrue(counts.home.contains("12 messages"), counts.home)

        // A day: nothing goes while Settings is open.
        XCTAssertTrue(UITest.scrollTo("settings.retention.messages", in: app))
        UITest.choose("1 Day", in: "settings.retention.messages", app: app)
        XCTAssertTrue(UITest.closeSettings(in: app))

        XCTAssertTrue(UITest.openSettings(in: app))
        counts = usage(in: app)
        XCTAssertTrue(counts.backups.contains("18 messages"), "the six old read messages should be gone: \(counts.backups)")
        XCTAssertTrue(counts.home.contains("12 messages"), "nothing there is a day old: \(counts.home)")

        XCTAssertTrue(UITest.scrollTo("settings.usage.deleteRead", in: app))
        UITest.element("settings.usage.deleteRead", in: app).tapOrClick()
        let confirm = app.buttons["settings.usage.confirmDeleteRead"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "Delete All Read Now should ask first")
        confirm.tapOrClick()

        // The page measures each time it opens, so it's opened again until
        // the delete has landed.
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        var home = ""
        for _ in 0..<5 where !home.contains("9 messages") {
            home = usage(in: app).home
        }
        XCTAssertTrue(home.contains("9 messages"), "home-alerts-k9's three read messages should be gone: \(home)")
        XCTAssertTrue(UITest.closeSettings(in: app))

        // Unread messages stayed: the global count is the fixture's.
        XCTAssertTrue(UITest.select("sidebar.row.all", expectingTitle: "Unread", in: app))
        XCTAssertEqual(UITest.element("messages.subtitle", in: app).text, "\(UITest.Fixture.unreadCount) unread")
    }

    /// Picks `choice` from a topic's Delete Messages After, in its context
    /// menu in the sidebar.
    @MainActor
    private static func chooseRetention(_ choice: String, on row: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        #if os(macOS)
        row.rightClick()
        let menu = app.menuItems["Delete Messages After"]
        #else
        row.press(forDuration: 1.2)
        let menu = app.buttons["Delete Messages After"]
        #endif
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "the topic menu should offer Delete Messages After")
        #if os(macOS)
        menu.hover()
        let item = app.menuItems[choice]
        #else
        menu.tap()
        let item = app.buttons[choice]
        #endif
        XCTAssertTrue(item.waitForExistence(timeout: 10), "Delete Messages After should offer \(choice)")
        item.tapOrClick()
    }

    /// Waits for the row's label to say, or stop saying, `phrase`.
    @MainActor
    private static func waitForLabel(of row: XCUIElement, containing phrase: String, _ expected: Bool) -> Bool {
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in row.text.contains(phrase) == expected }, object: nil
        )
        return XCTWaiter.wait(for: [changed], timeout: 10) == .completed
    }

    /// A topic's own setting, from its context menu in the sidebar, applies
    /// straight away, and the row says so to VoiceOver (#64) until it's set
    /// back to Default.
    @MainActor
    func testTopicOverrideFromTheSidebar() {
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(UITest.Fixture.renamedTopic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(row.text.contains("deletes"), "Backups has no setting of its own yet: \(row.text)")

        Self.chooseRetention("1 Day", on: row, in: app)
        XCTAssertTrue(Self.waitForLabel(of: row, containing: "deletes after 1 day", true),
                      "the row should say its own retention: \(row.text)")

        XCTAssertTrue(UITest.openSettings(in: app))
        let counts = usage(in: app)
        XCTAssertTrue(counts.backups.contains("18 messages"), "Backups' own setting should have pruned it: \(counts.backups)")
        XCTAssertTrue(counts.home.contains("12 messages"), counts.home)
        XCTAssertTrue(UITest.closeSettings(in: app))

        UITest.showSidebar(in: app)
        Self.chooseRetention("Default (Never)", on: row, in: app)
        XCTAssertTrue(Self.waitForLabel(of: row, containing: "deletes", false),
                      "back on Default, the row shouldn't mention retention: \(row.text)")
    }
}
