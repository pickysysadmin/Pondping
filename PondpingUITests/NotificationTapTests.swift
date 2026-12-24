//
//  NotificationTapTests.swift
//  PondpingUITests
//

import XCTest

/// A real notification, tapped on Springboard (#25).
///
/// The app posts a local notification for a fixture message
/// (`-PondpingUITestNotify`), built the way the extension builds a pushed one,
/// so the tap goes through the system and `NotificationRouter`'s delegate.
/// The deep-link test in `LastReadTests` calls the handler directly, so it
/// never caught a crash in the delegate, or a tap that stopped at the topic.
///
/// A cold launch can't be tested here: the system relaunches the app without
/// the test's launch arguments, so there's no fixture to open. The cold case
/// was checked by hand in #25.
nonisolated final class NotificationTapTests: XCTestCase {

    private static let notifyArgument = "-PondpingUITestNotify"
    private static let target = "fx5m12"

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if os(macOS)
        throw XCTSkip("Springboard banners are iOS only.")
        #endif
    }

    /// The app in the background: the tap brings it forward on the message.
    @MainActor
    func testTappingANotificationInTheBackgroundOpensTheMessage() {
        let app = launchAndAllow()
        // iOS only, or the Mac build of the UI tests fails: `press(_:)`
        // doesn't exist there, and `setUp` skips the class on the Mac anyway.
        #if os(iOS)
        XCUIDevice.shared.press(.home)
        #endif
        tapBanner()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "the tap should bring the app forward")
        assertOnTheMessage(in: app)
    }

    /// The app in front, on another screen: the banner still shows, and a tap
    /// on it opens the message.
    @MainActor
    func testTappingANotificationInTheForegroundOpensTheMessage() {
        let app = launchAndAllow()
        tapBanner()
        assertOnTheMessage(in: app)
    }

    /// Another message of the same topic already open (#131). The open detail
    /// covers the list, and the tap waited for the list to come back: the
    /// reader stayed on the old message, and Back opened the tapped one.
    @MainActor
    func testTappingANotificationWithAnotherMessageOpenReplacesIt() {
        let app = launchAndAllow(
            extra: [UITest.Fixture.deepLinkArgument, UITest.Fixture.firstNewMessage], landing: "detail.root"
        )
        tapBanner()
        // Back leads to the list only if the tapped message replaced the open one.
        assertOnTheMessage(in: app)
        XCTAssertFalse(UITest.element("detail.root", in: app).waitForExistence(timeout: 3), "nothing should open after Back")
    }

    /// A message of another topic open (#131). Changing the topic empties the
    /// stack, so a first fix that pushed the tapped message before that left
    /// the reader on the topic's list.
    @MainActor
    func testTappingANotificationWithAnotherTopicsMessageOpenOpensIt() {
        let app = launchAndAllow(
            extra: [UITest.Fixture.deepLinkArgument, UITest.Fixture.newestRenamedMessage], landing: "detail.root"
        )
        let title = UITest.element("detail.title", in: app)
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let before = title.label
        tapBanner()
        let end = Date.now.addingTimeInterval(20)
        var after = before
        while after == before, Date.now < end {
            if title.waitForExistence(timeout: 1) { after = title.label }
        }
        XCTAssertNotEqual(after, before, "the tapped message should replace the open one")
        assertOnTheMessage(in: app)
    }

    // MARK: - Steps

    @MainActor
    private func launchAndAllow(extra: [String] = [], landing: String = "sidebar.root") -> XCUIApplication {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument, Self.notifyArgument, Self.target] + extra)
        XCTAssertTrue(UITest.element(landing, in: app).waitForExistence(timeout: 20), "\(landing) should show first")
        // Only the first run on a simulator asks.
        let allow = Self.springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }
        return app
    }

    @MainActor
    private func tapBanner() {
        let banner = Self.springboard.descendants(matching: .any)["NotificationShortLookView"]
        XCTAssertTrue(banner.waitForExistence(timeout: 30), "the notification should be shown")
        banner.tap()
    }

    @MainActor
    private func assertOnTheMessage(in app: XCUIApplication) {
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 20), "the detail should open")
        XCTAssertTrue(UITest.goBack(in: app), "Back should close the detail")
        XCTAssertTrue(UITest.waitForHittable(UITest.element("messages.row.\(Self.target)", in: app)),
                      "the list should be on the tapped message")
    }

    @MainActor
    private static var springboard: XCUIApplication {
        XCUIApplication(bundleIdentifier: "com.apple.springboard")
    }
}
