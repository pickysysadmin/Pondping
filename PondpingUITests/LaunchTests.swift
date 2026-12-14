//
//  LaunchTests.swift
//  PondpingUITests
//

import XCTest

/// Launch coverage for the split-view shell (#5).
///
/// `nonisolated` because the project sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`,
/// which would otherwise clash with `XCTestCase`'s nonisolated overrides. Individual
/// tests opt back into the main actor where they drive the UI.
nonisolated final class LaunchTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSeededLaunchShowsTheSidebar() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 20))
        let unread = UITest.element("sidebar.row.all", in: app)
        XCTAssertTrue(unread.waitForExistence(timeout: 10))
        // `text`: the row is static text (#22), which the Mac reports as its value.
        XCTAssertEqual(unread.text, "Unread, \(UITest.Fixture.unreadCount) unread")
        XCTAssertTrue(UITest.element("sidebar.topic.\(UITest.Fixture.renamedTopic)", in: app).exists)
    }

    /// A fresh install: no servers, so the sidebar says so instead of drawing
    /// a header over nothing.
    @MainActor
    func testEmptyLaunchShowsTheNoServersState() {
        let app = UITest.launch(UITest.base)
        let empty = UITest.element("sidebar.empty", in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 20))
        XCTAssertTrue(empty.text.contains("No servers yet"), empty.text)
    }
}
