//
//  SidebarMarkAllReadTests.swift
//  PondpingUITests
//

import XCTest

/// Mark All as Read from the sidebar (#62), with no confirmation. The row's
/// accessibility label ends in ", N unread" while it has any, the words
/// VoiceOver reads, so the tests wait for the label without them.
nonisolated final class SidebarMarkAllReadTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// No confirmation: neither an alert nor an action sheet came up.
    @MainActor
    private func assertNoConfirmation(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.alerts.count, 0, "Mark All as Read from the sidebar shouldn't ask", file: file, line: line)
        XCTAssertEqual(app.sheets.count, 0, "Mark All as Read from the sidebar shouldn't ask", file: file, line: line)
    }

    @MainActor
    private func choose(_ identifier: String, in app: XCUIApplication) {
        let item = UITest.element(identifier, in: app)
        XCTAssertTrue(item.waitForExistence(timeout: 10), "the menu should offer \(identifier)")
        item.tapOrClick()
    }

    /// Touch-and-hold (right-click on the Mac) a topic with unread messages:
    /// its count goes, with nothing asked.
    @MainActor
    func testMarkTopicReadFromItsMenu() {
        let topic = "home-alerts-k9"
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(topic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.text.contains("unread"), "the fixture's \(topic) starts with unread messages: \(row.text)")

        #if os(macOS)
        row.rightClick()
        #else
        row.press(forDuration: 1.2)
        #endif
        choose("sidebar.markRead", in: app)

        XCTAssertTrue(UITest.waitForText(topic, of: row), "the row's unread count should go: \(row.text)")
        assertNoConfirmation(in: app)
    }

    /// The server's ••• menu (right-click on the Mac): every topic on it is
    /// marked read. ntfy.sh's one topic with messages is the fixture's
    /// "pondping-fixture-public".
    @MainActor
    func testMarkServerReadFromItsMenu() {
        let topic = "pondping-fixture-public"
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(topic)", in: app)
        XCTAssertTrue(UITest.scrollTo("sidebar.topic.\(topic)", in: app))
        XCTAssertTrue(row.text.contains("unread"), "the fixture's \(topic) starts with unread messages: \(row.text)")

        #if os(macOS)
        UITest.element("sidebar.server.ntfy.sh", in: app).rightClick()
        #else
        let menu = UITest.element("sidebar.serverMenu.ntfy.sh", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tapOrClick()
        #endif
        choose("sidebar.serverMarkRead", in: app)

        XCTAssertTrue(UITest.waitForText(topic, of: row), "the server's topic should lose its count: \(row.text)")
        assertNoConfirmation(in: app)
    }
}
