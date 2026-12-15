//
//  LastReadTests.swift
//  PondpingUITests
//

import XCTest

/// The last-read marker (#8) on `UITestFixture.lastReadTopic`: 50 messages,
/// 10 of them new since the marker.
nonisolated final class LastReadTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// #8's acceptance test: open the topic and the first new message is on
    /// screen with the divider.
    @MainActor
    func testOpeningATopicLandsOnTheFirstNewMessage() {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument])
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.lastReadTopic)",
                                    expectingTitle: UITest.Fixture.lastReadTitle, in: app))
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.lastReadUnread) unread",
                                         of: UITest.element("messages.subtitle", in: app)))

        // Under Unread every listed row is new, so there's nothing for a
        // divider to separate. All brings the 40 older messages back.
        UITest.filterSegment("All", in: app).tapOrClick()

        let divider = UITest.element("messages.lastReadDivider", in: app)
        XCTAssertTrue(divider.waitForExistence(timeout: 10), "the divider should be drawn")
        XCTAssertTrue(UITest.waitForHittable(divider), "the divider should be on screen")
        let firstNew = UITest.element("messages.row.\(UITest.Fixture.firstNewMessage)", in: app)
        XCTAssertTrue(UITest.waitForHittable(firstNew), "the first new message should be on screen")

        // Kept on a pass too, so the divider's look can be checked by eye.
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Landed on the divider"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// Scrolling up to the newest messages moves the marker past them, so
    /// the next visit has nothing new and no divider. This is the check that
    /// the scroll-phase and row-visibility callbacks fire inside a `List`.
    ///
    /// On the Mac the rows are measured by frame and the scroll by offset
    /// (#16), because an AppKit `List` reports every row visible and no
    /// scroll phases.
    @MainActor
    func testScrollingToTheNewestMovesTheMarker() throws {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument])
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.lastReadTopic)",
                                    expectingTitle: UITest.Fixture.lastReadTitle, in: app))
        UITest.filterSegment("All", in: app).tapOrClick()
        let divider = UITest.element("messages.lastReadDivider", in: app)
        XCTAssertTrue(UITest.waitForHittable(divider), "the visit starts on the divider")

        let newest = UITest.element("messages.row.fx5m0", in: app)
        let list = UITest.element("messages.root", in: app)
        // Up to the list's title row, not just until the newest row is
        // hittable (#44). Hittable means any part of it is on screen, and
        // seen means 60% of it. A swipe that stopped with fx5m0 peeking out
        // moved the marker only to fx5m1, which left fx5m0 new and the
        // divider drawn, in 2 runs of 3 on iPhone. At least one swipe, even
        // if a tall screen already shows the title: only the reader's scroll
        // counts rows as seen.
        let top = UITest.element("messages.title", in: app)
        var swipes = 0
        repeat {
            list.swipeDown()
            swipes += 1
        } while swipes < 4 && !UITest.waitForHittable(top, timeout: 3)
        XCTAssertTrue(UITest.waitForHittable(top), "the swipe should reach the top of the list")
        XCTAssertTrue(UITest.waitForHittable(newest), "the newest message should be on screen")
        // Past the scroll's settling, when the marker is written.
        sleep(1)

        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)",
                                    expectingTitle: UITest.Fixture.renamedTitle, in: app))
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.lastReadTopic)",
                                    expectingTitle: UITest.Fixture.lastReadTitle, in: app))
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        XCTAssertFalse(divider.exists, "everything was seen, so nothing is new")
    }

    /// The deep link #13 uses for a notification tap: an older message opens,
    /// and behind it the list is on that message with the divider still
    /// where the reader stopped, not moved by the open.
    @MainActor
    func testDeepLinkOpensTheMessageAndKeepsTheDivider() {
        let target = "fx5m12"
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument, UITest.Fixture.deepLinkArgument, target])
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 20), "the detail should open")

        // Not `waitForPane2`: it reads the title row at the top of the list,
        // which the landing has scrolled away.
        XCTAssertTrue(UITest.goBack(in: app), "Back should close the detail")
        XCTAssertTrue(UITest.waitForHittable(UITest.element("messages.row.\(target)", in: app)),
                      "the list should be on the linked message")
        // The divider sits just above the marker (fx5m10), two rows above
        // the target, so it's on screen too.
        let divider = UITest.element("messages.lastReadDivider", in: app)
        XCTAssertTrue(divider.waitForExistence(timeout: 5), "the divider should be drawn from before the open")
        // A row's worth, not the 280-point row a squeezed `Label` once made.
        XCTAssertLessThan(divider.frame.height, 60)
    }
}
