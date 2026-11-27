//
//  NavigationTests.swift
//  PondpingUITests
//

import XCTest

/// The shell's navigation on the seeded fixture (#5).
nonisolated final class NavigationTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// #5's acceptance test: select Unread, select a topic, then open and
    /// close Settings.
    @MainActor
    func testSelectUnreadThenATopicThenOpenAndCloseSettings() {
        let app = UITest.launch()

        XCTAssertTrue(
            UITest.select("sidebar.row.all", expectingTitle: "Unread", in: app),
            "selecting Unread should show it in Pane 2"
        )
        XCTAssertEqual(
            UITest.element("messages.subtitle", in: app).text,
            "\(UITest.Fixture.unreadCount) unread"
        )

        XCTAssertTrue(
            UITest.select(
                "sidebar.topic.\(UITest.Fixture.renamedTopic)",
                expectingTitle: UITest.Fixture.renamedTitle,
                in: app
            ),
            "selecting a topic should show its local name in Pane 2"
        )
        XCTAssertEqual(
            UITest.element("messages.subtitle", in: app).text,
            "\(UITest.Fixture.renamedUnread) unread"
        )

        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")
        XCTAssertTrue(UITest.closeSettings(in: app), "Settings should close")
        XCTAssertTrue(UITest.element("sidebar.root", in: app).exists)
    }

    /// A cold launch puts back the scope and filter (`ReadingSession`). The
    /// second launch keeps the scratch defaults the first one wrote.
    ///
    /// The scope is Unread rather than a topic, because the in-memory fixture
    /// reseeds with fresh UUIDs on every launch, so a stored topic never
    /// exists on the next one. That case is the third launch, which must fall
    /// back to Unread rather than select a row that isn't there.
    @MainActor
    func testRelaunchRestoresTheScopeAndFilter() {
        let first = UITest.launch()
        XCTAssertTrue(UITest.select("sidebar.row.all", expectingTitle: "Unread", in: first))
        let all = UITest.filterSegment("All", in: first)
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        all.tapOrClick()
        XCTAssertTrue(UITest.isChosen(all))
        first.terminate()

        let second = UITest.launch(extra: [UITest.keepSettings])
        XCTAssertTrue(UITest.waitForPane2(title: "Unread", in: second, timeout: 20))
        // On a phone the restored selection is what pushes Pane 2, so its
        // title being hittable there means the scope came back, not the
        // default. The title, not `messages.root`: since #7 that's a `List`,
        // and a collection view isn't reported hittable straight after launch.
        if UITest.isCompact {
            let heading = UITest.element("messages.title", in: second)
            let onScreen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: heading)
            XCTAssertEqual(XCTWaiter.wait(for: [onScreen], timeout: 10), .completed)
        }
        XCTAssertTrue(UITest.isChosen(UITest.filterSegment("All", in: second)), "the All filter should be restored")

        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: second
        ))
        second.terminate()

        // The launch state: on a phone that's Pane 1 with nothing pushed, and
        // on iPad and Mac the detail column's Unread fallback.
        let third = UITest.launch(extra: [UITest.keepSettings])
        if UITest.isCompact {
            // The Unread row, not `sidebar.root`: the collection view isn't
            // reported hittable straight after launch even when it's on screen.
            let unread = UITest.element("sidebar.row.all", in: third)
            XCTAssertTrue(unread.waitForExistence(timeout: 20))
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: unread)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed,
                           "a restore onto a missing subscription stays on Pane 1")
            XCTAssertFalse(UITest.element("messages.root", in: third).exists, "nothing should be pushed")
        } else {
            XCTAssertTrue(
                UITest.waitForPane2(title: "Unread", in: third, timeout: 20),
                "a restore onto a missing subscription falls back to Unread"
            )
        }
    }
}
