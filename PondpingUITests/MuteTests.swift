//
//  MuteTests.swift
//  PondpingUITests
//

import XCTest

/// Muting and unmuting a topic (#40), on the fixture's "home-alerts-k9",
/// which starts unmuted. The row's accessibility label says "muted" when it
/// is, the same words VoiceOver reads, so the tests read that.
nonisolated final class MuteTests: XCTestCase {

    static let topic = "home-alerts-k9"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func row(in app: XCUIApplication) -> XCUIElement {
        UITest.element("sidebar.topic.\(Self.topic)", in: app)
    }

    @MainActor
    private func waitForMuted(_ row: XCUIElement) -> Bool {
        UITest.waitForText(containing: ", muted", of: row)
    }

    /// Long press on iOS and iPadOS, a right click on the Mac, then the
    /// item by its identifier: its VoiceOver label carries the state, so the
    /// title alone doesn't name it.
    @MainActor
    private func chooseMute(on row: XCUIElement, in app: XCUIApplication) {
        #if os(macOS)
        row.rightClick()
        #else
        row.press(forDuration: 1.2)
        #endif
        let item = UITest.element("sidebar.mute", in: app)
        XCTAssertTrue(item.waitForExistence(timeout: 10), "the topic menu should offer Mute or Unmute")
        item.tapOrClick()
    }

    /// From the context menu, on every platform: Mute adds "muted" to the
    /// row, and Unmute takes it off again.
    @MainActor
    func testMuteAndUnmuteFromTheContextMenu() {
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        let row = row(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let unmuted = row.text
        XCTAssertFalse(unmuted.contains("muted"), "the fixture's \(Self.topic) starts unmuted: \(unmuted)")

        chooseMute(on: row, in: app)
        XCTAssertTrue(waitForMuted(row), "Mute should mark the row muted: \(row.text)")

        chooseMute(on: row, in: app)
        XCTAssertTrue(UITest.waitForText(unmuted, of: row), "Unmute should restore the row: \(row.text)")
    }

    /// The Mac's Topic menu has the same item for the selected topic (#16's
    /// "every action" from the keyboard), and its title follows the state.
    @MainActor
    func testMuteFromTheTopicMenu() throws {
        #if !os(macOS)
        throw XCTSkip("The Topic menu is the Mac's menu bar.")
        #else
        let app = UITest.launch()
        XCTAssertTrue(UITest.select("sidebar.topic.\(Self.topic)", expectingTitle: Self.topic, in: app))
        let row = row(in: app)
        let unmuted = row.text

        app.menuBars.menuBarItems["Topic"].click()
        app.menuBars.menuItems["Mute"].click()
        XCTAssertTrue(waitForMuted(row), "Topic ▸ Mute should mark the row muted: \(row.text)")

        app.menuBars.menuBarItems["Topic"].click()
        app.menuBars.menuItems["Unmute"].click()
        XCTAssertTrue(UITest.waitForText(unmuted, of: row), "Topic ▸ Unmute should restore the row: \(row.text)")
        #endif
    }
}
