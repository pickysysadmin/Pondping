//
//  QuickActionTests.swift
//  PondpingUITests
//

import XCTest

/// The Home Screen icon's touch-and-hold menu (#94).
///
/// Only with the app still running. As in `NotificationTapTests`, the system
/// cold-launches the app without the test's arguments, on the real store. The
/// cold case was checked by hand (`docs/notes/55-icon-quick-action.md`).
nonisolated final class QuickActionTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if os(macOS)
        throw XCTSkip("Home Screen quick actions are iOS only.")
        #endif
    }

    #if os(iOS)
    @MainActor
    func testMarkAllAsReadFromTheIcon() {
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let inbox = UITest.element("sidebar.row.all", in: app)
        XCTAssertTrue(inbox.waitForExistence(timeout: 10))
        XCTAssertTrue(inbox.text.contains("unread"), "the fixture starts with unread messages: \(inbox.text)")

        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let icon = springboard.icons["Pondping"].firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 10), "the icon should be on the Home Screen")
        for _ in 0..<5 where !icon.isHittable { springboard.swipeLeft() }
        XCTAssertTrue(UITest.waitForHittable(icon))
        icon.press(forDuration: 1.2)
        let item = springboard.buttons["Mark All as Read"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "the icon's menu should offer Mark All as Read")
        item.tap()

        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "the system opens the app")
        let gone = NSPredicate { _, _ in !inbox.text.contains("unread") }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 10),
                       .completed, "nothing should be left unread: \(inbox.text)")
        XCTAssertEqual(app.alerts.count, 0, "nothing is asked")
    }
    #endif
}
