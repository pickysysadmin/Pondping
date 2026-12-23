//
//  MessageFlowTests.swift
//  PondpingUITests
//

import XCTest

/// Pane 2 on the seeded fixture (#7): open a message, mark all read, and
/// toggle the unread filter.
nonisolated final class MessageFlowTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// The publisher chose the request, so the reader sees where it goes
    /// before anything is sent (#7, #108). The status line is set as soon as
    /// a send starts, and stays, so without one nothing was sent.
    @MainActor
    func testAnHTTPActionAsksBeforeSending() {
        let app = UITest.launch()
        let topic = UITest.Fixture.renamedTopic
        XCTAssertTrue(UITest.select("sidebar.topic.\(topic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.scrollTo("detail.action.1", in: app), "the http action should be in the detail")

        UITest.element("detail.action.1", in: app).tapOrClick()

        let status = UITest.element("detail.action.status", in: app)
        XCTAssertFalse(status.waitForExistence(timeout: 3), "the tap alone sent the request")
        XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForExistence(timeout: 5),
                      "the action should ask first")
        XCTAssertFalse(status.exists)
    }

    /// The fixture's label has 60 line breaks in it. As the dialog's title,
    /// with only its bidi characters removed, it pushed the host out of view
    /// and left Send Request on screen (#115). At the largest text size, where
    /// even a cleaned label of full length did.
    @MainActor
    func testALabelCannotHideTheHostInTheConfirmation() {
        let app = UITest.launch(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        XCTAssertTrue(UITest.scrollTo("messages.row.\(UITest.Fixture.httpActionMessage)", in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        // At this size its middle can be under the iPad's bottom bar, which
        // takes the tap.
        if row.frame.midY > app.windows.firstMatch.frame.maxY * 0.85 { UITest.scroll(app, towardsEnd: true) }
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.scrollTo("detail.action.1", in: app), "the http action should be in the detail")
        UITest.element("detail.action.1", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForExistence(timeout: 5))

        let host = app.staticTexts["Sends a POST request to pond.example."]
        XCTAssertTrue(host.waitForExistence(timeout: 5), "the confirmation should name the host")
        let label = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Restart' AND label ENDSWITH 'the pond'")).firstMatch
        XCTAssertTrue(label.exists, "the confirmation should show the label")
        XCTAssertLessThan(host.frame.minY, label.frame.minY, "the host comes before the publisher's label")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(host.frame), "the host should be on screen: \(host.frame)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "http-confirmation-hostile-label"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// #7's acceptance test.
    @MainActor
    func testOpenAMessageThenMarkAllReadAndToggleTheFilter() {
        let app = UITest.launch()
        let topic = UITest.Fixture.renamedTopic
        XCTAssertTrue(UITest.select("sidebar.topic.\(topic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let subtitle = UITest.element("messages.subtitle", in: app)
        XCTAssertEqual(subtitle.text, "\(UITest.Fixture.renamedUnread) unread")

        // Open the newest message, a markdown one, and check it renders.
        let newest = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        newest.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.element("detail.body", in: app).waitForExistence(timeout: 5))

        // Opening marked it read, and on the way back it's still listed
        // under Unread as the sticky message.
        XCTAssertTrue(UITest.goBack(in: app), "Back should close the detail")
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.renamedUnread - 1) unread", of: subtitle))
        XCTAssertTrue(newest.waitForExistence(timeout: 5), "the message just read stays visible")

        // All, then back to Unread.
        let all = UITest.filterSegment("All", in: app)
        all.tapOrClick()
        XCTAssertTrue(UITest.isChosen(all))
        UITest.filterSegment("Unread", in: app).tapOrClick()
        XCTAssertTrue(UITest.isChosen(UITest.filterSegment("Unread", in: app)))

        // Mark all read, through the confirmation.
        UITest.element("messages.bar.markAllRead", in: app).tapOrClick()
        let confirm = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Mark ' AND label ENDSWITH 'as Read'")
        ).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "mark all read should ask first")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "mark-all-confirmation"
        attachment.lifetime = .keepAlways
        add(attachment)
        #if !os(macOS)
        // Anchored on the bar's button, not mid-screen on the first row
        // (#35). The Mac centres it over the window instead.
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(confirm.frame.midY, window.midY,
                             "the confirmation should sit by the bottom bar's button, not mid-screen")
        #endif
        confirm.tapOrClick()
        XCTAssertTrue(UITest.waitForText("0 unread", of: subtitle))
        XCTAssertTrue(UITest.element("messages.empty", in: app).waitForExistence(timeout: 5),
                      "Unread is empty once everything is read")

        // All still has every message.
        all.tapOrClick()
        XCTAssertTrue(UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(UITest.element("messages.empty", in: app).exists)
    }
}
