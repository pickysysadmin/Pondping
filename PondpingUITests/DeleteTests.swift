//
//  DeleteTests.swift
//  PondpingUITests
//

import XCTest

/// Deleting a single message (#42), on the renamed fixture topic's newest
/// message, which starts unread: its row goes, the topic's unread count
/// drops by one, and the undo banner puts both back.
nonisolated final class DeleteTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// Opens the renamed topic and waits for its newest row.
    @MainActor
    private func openTopic(in app: XCUIApplication) -> (row: XCUIElement, subtitle: XCUIElement) {
        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: app
        ))
        let row = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let subtitle = UITest.element("messages.subtitle", in: app)
        XCTAssertEqual(subtitle.text, "\(UITest.Fixture.renamedUnread) unread")
        return (row, subtitle)
    }

    @MainActor
    private func assertDeleted(_ row: XCUIElement, subtitle: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(row.waitForNonExistence(timeout: 10), "the deleted row should leave the list")
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.renamedUnread - 1) unread", of: subtitle),
                      "the unread count should drop: \(subtitle.text)")
        XCTAssertTrue(UITest.element("undo.banner", in: app).waitForExistence(timeout: 5),
                      "a delete should offer an undo")
    }

    /// #42's iPhone acceptance test: a trailing swipe shows Delete, a tap on
    /// it deletes, and Undo brings the message back.
    @MainActor
    func testSwipeToDeleteThenUndo() throws {
        #if os(macOS)
        throw XCTSkip("The swipe is iOS and iPadOS only; the Mac uses the context menu.")
        #else
        let app = UITest.launch()
        let (row, subtitle) = openTopic(in: app)

        // All the way across, which would delete if full swipes were allowed
        // (#42, #108). `swipeLeft()` is too short to tell.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).press(
            forDuration: 0.05,
            thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)),
            withVelocity: .default,
            thenHoldForDuration: 0.2
        )
        let delete = UITest.element("messages.row.swipeDelete", in: app)
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "a trailing swipe should show Delete")
        XCTAssertTrue(row.exists, "the swipe alone deletes nothing")
        XCTAssertFalse(UITest.element("undo.banner", in: app).exists, "the swipe alone deletes nothing")
        delete.tap()
        assertDeleted(row, subtitle: subtitle, in: app)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "undo-banner"
        shot.lifetime = .keepAlways
        add(shot)

        UITest.element("undo.button", in: app).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Undo should bring the message back")
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.renamedUnread) unread", of: subtitle))
        XCTAssertTrue(UITest.element("undo.banner", in: app).waitForNonExistence(timeout: 5))
        #endif
    }

    /// #42's Mac acceptance test, and the long press on iOS: Delete in the
    /// row's context menu.
    @MainActor
    func testDeleteFromTheContextMenu() {
        let app = UITest.launch()
        let (row, subtitle) = openTopic(in: app)

        #if os(macOS)
        row.rightClick()
        #else
        row.press(forDuration: 1.2)
        #endif
        let delete = UITest.element("messages.row.delete", in: app)
        XCTAssertTrue(delete.waitForExistence(timeout: 10), "the row's menu should offer Delete")
        delete.tapOrClick()

        assertDeleted(row, subtitle: subtitle, in: app)
    }

    /// The detail's Delete closes the page and takes the row with it.
    @MainActor
    func testDeleteFromTheDetail() {
        let app = UITest.launch()
        let (row, _) = openTopic(in: app)
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10))

        UITest.element("detail.delete", in: app).tapOrClick()

        XCTAssertTrue(UITest.element("detail.root", in: app).waitForNonExistence(timeout: 10),
                      "the detail should close")
        XCTAssertTrue(row.waitForNonExistence(timeout: 10), "the deleted message should leave the list")
        XCTAssertTrue(UITest.element("undo.banner", in: app).waitForExistence(timeout: 5))
    }
}
