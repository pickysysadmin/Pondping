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

    /// The Usage by Topic summaries for the two topics.
    @MainActor
    private func usage(in app: XCUIApplication) -> (backups: String, home: String) {
        (Self.summary("Backups", in: app), Self.summary("home-alerts-k9", in: app))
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

        let deleted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in RetentionTests.summary("home-alerts-k9", in: app).contains("9 messages") }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 10), .completed,
                       "home-alerts-k9's three read messages should be gone: \(Self.summary("home-alerts-k9", in: app))")
        XCTAssertTrue(UITest.closeSettings(in: app))

        // Unread messages stayed: the global count is the fixture's.
        XCTAssertTrue(UITest.select("sidebar.row.all", expectingTitle: "Unread", in: app))
        XCTAssertEqual(UITest.element("messages.subtitle", in: app).text, "\(UITest.Fixture.unreadCount) unread")
    }

    /// A topic's own setting, from its context menu in the sidebar, applies
    /// straight away.
    @MainActor
    func testTopicOverrideFromTheSidebar() {
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(UITest.Fixture.renamedTopic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        #if os(macOS)
        row.rightClick()
        #else
        row.press(forDuration: 1.2)
        #endif

        #if os(macOS)
        let menu = app.menuItems["Delete Messages After"]
        #else
        let menu = app.buttons["Delete Messages After"]
        #endif
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "the topic menu should offer Delete Messages After")
        #if os(macOS)
        menu.hover()
        let day = app.menuItems["1 Day"]
        #else
        menu.tap()
        let day = app.buttons["1 Day"]
        #endif
        XCTAssertTrue(day.waitForExistence(timeout: 10))
        day.tapOrClick()

        XCTAssertTrue(UITest.openSettings(in: app))
        let counts = usage(in: app)
        XCTAssertTrue(counts.backups.contains("18 messages"), "Backups' own setting should have pruned it: \(counts.backups)")
        XCTAssertTrue(counts.home.contains("12 messages"), counts.home)
    }
}
