//
//  MissedMessagesTests.swift
//  PondpingUITests
//

import XCTest

/// The notice that a server left out a topic's oldest messages (#109). The
/// fixture marks Backups, as sync does when the server says so.
nonisolated final class MissedMessagesTests: XCTestCase {

    private static let missed = ["-PondpingUITestFixtureMissed"]

    override func setUp() {
        continueAfterFailure = false
    }

    /// Opens Backups, checking its sidebar row first.
    @MainActor
    private func openBackups(extra: [String]) -> XCUIApplication {
        let app = UITest.launch(extra: extra)
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(UITest.Fixture.renamedTopic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText(containing: "older messages missed", of: row), "the row should be marked: \(row.text)")
        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: app
        ))
        XCTAssertTrue(UITest.element("messages.missed", in: app).waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    private func attachScreenshot(of app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testNoticeIsShownAndDismissed() {
        let app = openBackups(extra: Self.missed)
        attachScreenshot(of: app)
        UITest.element("messages.missed.dismiss", in: app).tapOrClick()
        XCTAssertTrue(UITest.waitForGone(UITest.element("messages.missed", in: app)))

        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(UITest.Fixture.renamedTopic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(row.text.contains("missed"), "Dismiss should clear the row's mark: \(row.text)")
    }

    /// At AX5 the text is long enough to push Dismiss off the screen, and it
    /// has to be reachable all the same.
    @MainActor
    func testNoticeAtTheLargestTextSize() throws {
        #if os(macOS)
        throw XCTSkip("macOS has no Dynamic Type")
        #else
        let app = openBackups(extra: Self.missed + UITest.largestTextSize)
        XCTAssertTrue(UITest.scrollTo("messages.missed.dismiss", in: app))
        attachScreenshot(of: app)
        UITest.element("messages.missed.dismiss", in: app).tapOrClick()
        XCTAssertTrue(UITest.waitForGone(UITest.element("messages.missed", in: app)))
        #endif
    }
}
