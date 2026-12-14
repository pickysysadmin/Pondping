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

    // MARK: - Steps

    @MainActor
    private func launchAndAllow() -> XCUIApplication {
        let app = UITest.launch(extra: [UITest.Fixture.lastReadArgument, Self.notifyArgument, Self.target])
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 20))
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
