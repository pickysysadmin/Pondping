//
//  PriorityInboxTests.swift
//  PondpingUITests
//

import XCTest

/// Priority inboxes under Unread (#41), on the seeded fixture. Its unread
/// messages at 5 are 6 outside the muted "ci-builds" and 7 with it, and at 4
/// they're 4 and 5. Unread holds all 38, muted or not.
nonisolated final class PriorityInboxTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private static let inboxes = ["urgent", "high", "default", "low", "min"]

    @MainActor
    private func row(_ inbox: String, in app: XCUIApplication) -> XCUIElement {
        UITest.element("sidebar.row.priority.\(inbox)", in: app)
    }

    /// Flips each named toggle in Settings, then closes it.
    @MainActor
    private func flipInSettings(_ toggles: [String], in app: XCUIApplication) {
        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")
        for toggle in toggles {
            let identifier = "settings.priorityInbox.\(toggle)"
            XCTAssertTrue(UITest.scrollTo(identifier, in: app), "\(identifier) should be in Settings")
            let was = UITest.isOn(identifier, in: app)
            UITest.flip(identifier, in: app)
            let deadline = Date.now.addingTimeInterval(5)
            while UITest.isOn(identifier, in: app) == was, Date.now < deadline {
                RunLoop.current.run(until: .now.addingTimeInterval(0.2))
            }
            XCTAssertNotEqual(UITest.isOn(identifier, in: app), was, "\(identifier) should flip")
        }
        XCTAssertTrue(UITest.closeSettings(in: app), "Settings should close")
        UITest.showSidebar(in: app)
    }

    /// With every toggle off, which is the default, the sidebar is as it was
    /// before #41: Unread and the topics, no inbox rows.
    @MainActor
    func testInboxesAreOffByDefault() {
        let app = UITest.launch()
        UITest.showSidebar(in: app)
        XCTAssertTrue(UITest.element("sidebar.row.all", in: app).waitForExistence(timeout: 20))
        for inbox in Self.inboxes {
            XCTAssertFalse(row(inbox, in: app).exists, "\(inbox) should be hidden until turned on")
        }
    }

    /// Urgent and High appear under Unread with their counts, leaving the
    /// muted topic out. Reading the Urgent inbox moves its count, Unread's,
    /// and including muted topics brings the muted one's message back.
    @MainActor
    func testUrgentAndHighShowTheirUnreadMessages() {
        let app = UITest.launch()
        flipInSettings(["urgent", "high"], in: app)

        let urgent = row("urgent", in: app)
        XCTAssertTrue(urgent.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText("Urgent, 6 unread", of: urgent), "Urgent's count: \(urgent.text)")
        XCTAssertTrue(UITest.waitForText("High, 4 unread", of: row("high", in: app)))
        for inbox in ["default", "low", "min"] {
            XCTAssertFalse(row(inbox, in: app).exists, "\(inbox) is still off")
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "priority-inboxes"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        XCTAssertTrue(UITest.select("sidebar.row.priority.urgent", expectingTitle: "Urgent", in: app))
        let subtitle = UITest.element("messages.subtitle", in: app)
        XCTAssertTrue(UITest.waitForText("6 unread", of: subtitle))

        UITest.element("messages.bar.markAllRead", in: app).tapOrClick()
        let confirm = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Mark ' AND label ENDSWITH 'as Read'")
        ).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "mark all read should ask first")
        confirm.tapOrClick()
        XCTAssertTrue(UITest.waitForText("0 unread", of: subtitle))

        UITest.showSidebar(in: app)
        XCTAssertTrue(UITest.waitForText("Urgent", of: row("urgent", in: app)), "Urgent is read: \(row("urgent", in: app).text)")
        XCTAssertTrue(UITest.waitForText("Unread, 32 unread", of: UITest.element("sidebar.row.all", in: app)))
        XCTAssertTrue(UITest.waitForText("High, 4 unread", of: row("high", in: app)), "High is untouched")

        // The muted topic's Urgent message was never in the inbox, so it's
        // still unread, and including muted topics shows it.
        flipInSettings(["includeMuted"], in: app)
        XCTAssertTrue(UITest.waitForText("Urgent, 1 unread", of: row("urgent", in: app)))
        XCTAssertTrue(UITest.waitForText("High, 5 unread", of: row("high", in: app)))
    }

    /// Turning off the inbox being read takes its row away and returns the
    /// reader to Unread. A phone is back on Pane 1 to reach Settings, so
    /// there's no list to check there, only the row.
    @MainActor
    func testTurningOffTheSelectedInboxReturnsToUnread() {
        let app = UITest.launch()
        flipInSettings(["urgent"], in: app)
        XCTAssertTrue(UITest.select("sidebar.row.priority.urgent", expectingTitle: "Urgent", in: app))

        flipInSettings(["urgent"], in: app)
        XCTAssertTrue(UITest.waitForGone(row("urgent", in: app)), "the Urgent row should go")
        if !UITest.isCompact {
            XCTAssertTrue(UITest.waitForPane2(title: "Unread", in: app), "Pane 2 should fall back to Unread")
        }
    }

    /// A cold launch puts the reader back in the inbox they were reading.
    @MainActor
    func testRelaunchRestoresAnInbox() {
        let first = UITest.launch()
        flipInSettings(["urgent"], in: first)
        XCTAssertTrue(UITest.select("sidebar.row.priority.urgent", expectingTitle: "Urgent", in: first))
        first.terminate()

        let second = UITest.launch(extra: [UITest.keepSettings])
        XCTAssertTrue(UITest.waitForPane2(title: "Urgent", in: second, timeout: 20), "the inbox should be restored")
        second.terminate()
    }
}
