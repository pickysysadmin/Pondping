//
//  MacKeyboardTests.swift
//  PondpingUITests
//

import XCTest

/// The Mac's menu bar and keyboard (#16), on `UITestFixture.lastReadTopic`:
/// 50 messages, `fx5m0` the newest and `fx5m0`–`fx5m9` unread.
///
/// Mac only. An iPad with a keyboard gets the same menus, but XCUITest on
/// the simulator doesn't drive a hardware keyboard's shortcuts reliably.
nonisolated final class MacKeyboardTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if !os(macOS)
        throw XCTSkip("The menu bar and keyboard tests run on the Mac.")
        #endif
    }

    /// The sidebar row's whole label, which carries the topic's unread
    /// count. The list is covered while the detail is open, so the count is
    /// read from here.
    @MainActor
    private func waitForUnread(_ count: Int, in app: XCUIApplication) -> Bool {
        let row = UITest.element("sidebar.topic.\(UITest.Fixture.lastReadTopic)", in: app)
        return UITest.waitForText("\(UITest.Fixture.lastReadTitle), \(count) unread", of: row)
    }

    @MainActor
    private func openReading(in app: XCUIApplication) {
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.lastReadTopic)",
                                    expectingTitle: UITest.Fixture.lastReadTitle, in: app))
        // ⇧⌘H, View ▸ Hide Read Messages, from Unread to All, so read
        // messages stay listed for k to go back to.
        app.typeKey("h", modifierFlags: [.command, .shift])
        XCTAssertTrue(UITest.isChosen(UITest.filterSegment("All", in: app)), "⇧⌘H should show read messages")
        XCTAssertTrue(UITest.waitForHittable(UITest.element("messages.lastReadDivider", in: app)))
    }

    /// j and k go between messages, from the one just read. The Go menu's
    /// ⌥⌘↓ and ⌥⌘↑ do the same, ⇧⌘U marks unread, and ⌘[ goes back, which
    /// SwiftUI's `NavigationStack` doesn't bind on the Mac by itself (#7).
    @MainActor
    func testKeysMoveBetweenMessages() {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument])
        openReading(in: app)
        let detail = UITest.element("detail.root", in: app)

        let row = UITest.element("messages.row.fx5m8", in: app)
        XCTAssertTrue(UITest.waitForHittable(row))
        row.tapOrClick()
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForUnread(9, in: app), "opening fx5m8 marks it read")

        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(UITest.waitForGone(detail), "⌘[ should close the detail")

        // From the list: the message after the one just read.
        app.typeKey("j", modifierFlags: [])
        XCTAssertTrue(detail.waitForExistence(timeout: 10), "j should open a message from the list")
        XCTAssertTrue(waitForUnread(8, in: app), "j opens fx5m9")

        // From the detail.
        app.typeKey("k", modifierFlags: [])
        app.typeKey("k", modifierFlags: [])
        XCTAssertTrue(waitForUnread(7, in: app), "k, k: back over fx5m8 to fx5m7")
        app.typeKey(.upArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(waitForUnread(6, in: app), "⌥⌘↑ opens fx5m6")
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(waitForUnread(6, in: app), "↓ back to fx5m7, already read")

        app.typeKey("u", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitForUnread(7, in: app), "⇧⌘U marks the open message unread")

        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(UITest.waitForGone(detail))
    }

    /// Space pages the list down and Shift-Space back up. The landing puts
    /// the divider low on screen, so a page down takes it off the top.
    @MainActor
    func testSpacePagesTheList() {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument])
        openReading(in: app)
        let divider = UITest.element("messages.lastReadDivider", in: app)
        // Keyboard focus in Pane 2, as after reading a message.
        let row = UITest.element("messages.row.fx5m8", in: app)
        XCTAssertTrue(UITest.waitForHittable(row))
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10))
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(UITest.waitForHittable(divider))

        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(UITest.waitForGone(divider, hittable: true), "Space should page the divider away")
        app.typeKey(" ", modifierFlags: .shift)
        XCTAssertTrue(UITest.waitForHittable(divider), "Shift-Space should page back to it")
    }

    /// The menus reach what's otherwise a button or a context menu: Find,
    /// Mark All as Read, Subscribe, Rename.
    @MainActor
    func testMenusReachTheActions() {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument])
        openReading(in: app)

        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(UITest.element("messages.search.field", in: app).waitForExistence(timeout: 5), "⌘F should show the search field")

        app.typeKey("k", modifierFlags: .command)
        let confirm = UITest.element("messages.markAllRead.confirm", in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "⌘K should ask to mark all as read")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITest.waitForGone(confirm))

        app.menuBars.menuBarItems["Topic"].click()
        app.menuBars.menuItems["Rename…"].click()
        let name = UITest.element("rename.name", in: app)
        XCTAssertTrue(name.waitForExistence(timeout: 5), "Topic ▸ Rename… should open the rename sheet")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITest.waitForGone(name))

        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(UITest.element("subscribe.topic", in: app).waitForExistence(timeout: 5), "⌘N should open Subscribe")
    }

    /// The one window (#16): ⌘W closes it and the app keeps running, and
    /// the Window menu brings it back working. A click in the window brought
    /// back this way once opened nothing.
    @MainActor
    func testTheWindowComesBackFromTheWindowMenu() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 20))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(UITest.waitForGone(app.windows.firstMatch), "⌘W should close the window")
        XCTAssertEqual(app.state, .runningForeground, "closing the window shouldn't quit")

        app.menuBars.menuBarItems["Window"].click()
        app.menuBars.menuItems["Pondping"].firstMatch.click()
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)",
                                    expectingTitle: UITest.Fixture.renamedTitle, in: app))
        UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "a row should open in the reopened window")
    }
}
