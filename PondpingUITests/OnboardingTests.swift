//
//  OnboardingTests.swift
//  PondpingUITests
//

import XCTest

/// The first launch's welcome and Instant Push setup (#13). The push check
/// runs against a stub (`-PondpingUITestPushCheck`), so both of its verdicts
/// can be checked without a server or APNs. The real check is unit-tested in
/// `PushHealthCheckTests`.
nonisolated final class OnboardingTests: XCTestCase {

    static let showWelcome = "-PondpingUITestShowWelcome"
    static let pushCheck = "-PondpingUITestPushCheck"

    override func setUp() {
        continueAfterFailure = false
    }

    /// Welcome, Add Your Server, then Instant Push with the server's own
    /// address in the snippet and a working check.
    @MainActor
    func testWelcomeLeadsToServerAndWorkingPushCheck() {
        let app = UITest.launch(UITest.base, extra: [Self.showWelcome, Self.pushCheck, "working"])

        let addServer = UITest.element("welcome.addServer", in: app)
        XCTAssertTrue(addServer.waitForExistence(timeout: 10), "a first launch shows the welcome")
        addServer.tapOrClick()

        let address = UITest.element("addServer.address", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 10), "Add Your Server opens Add Server")
        address.tapOrClick()
        address.typeText("ntfy.example.com")
        UITest.element("addServer.add", in: app).tapOrClick()

        let snippet = UITest.element("pushSetup.snippet", in: app)
        XCTAssertTrue(snippet.waitForExistence(timeout: 10), "a self-hosted server goes on to Instant Push")
        XCTAssertTrue(snippet.text.contains(#"base-url: "https://ntfy.example.com""#), snippet.text)
        XCTAssertTrue(snippet.text.contains("upstream-base-url: "), snippet.text)

        UITest.element("pushSetup.check", in: app).tapOrClick()
        let result = UITest.element("pushSetup.result", in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText(containing: "Working", of: result), result.text)

        UITest.element("pushSetup.done", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("sidebar.empty.subscribe", in: app).waitForExistence(timeout: 10),
                      "Done returns to the app with the server added")
    }

    /// Not Now closes the welcome for good: a relaunch doesn't show it again.
    @MainActor
    func testNotNowSkipsTheWelcome() {
        let app = UITest.launch(UITest.base, extra: [Self.showWelcome])
        let notNow = UITest.element("welcome.notNow", in: app)
        XCTAssertTrue(notNow.waitForExistence(timeout: 10))
        notNow.tapOrClick()
        XCTAssertTrue(UITest.element("sidebar.empty.addServer", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(UITest.element("welcome.root", in: app).exists)

        app.terminate()
        let relaunched = UITest.launch(UITest.base, extra: [Self.showWelcome, UITest.keepSettings])
        XCTAssertTrue(UITest.element("sidebar.empty.addServer", in: relaunched).waitForExistence(timeout: 10))
        XCTAssertFalse(UITest.element("welcome.root", in: relaunched).exists, "the welcome is shown once")
    }

    /// A server with no relay wiring is reported as not configured, from its
    /// row in Settings, and the row says so afterwards.
    @MainActor
    func testSettingsPushCheckReportsNotConfigured() {
        let app = UITest.launch(extra: [Self.pushCheck, "notConfigured"])
        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")

        let host = "ntfy.pond.example:8443"
        let row = UITest.element("settings.server.\(host)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText(containing: "Instant push not checked", of: row), row.text)

        UITest.element("settings.server.\(host).push", in: app).tapOrClick()
        let check = UITest.element("pushSetup.check", in: app)
        XCTAssertTrue(check.waitForExistence(timeout: 10))
        check.tapOrClick()
        let result = UITest.element("pushSetup.result", in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText(containing: "Not configured", of: result), result.text)

        UITest.element("pushSetup.done", in: app).tapOrClick()
        XCTAssertTrue(UITest.waitForText(containing: "Instant push not configured", of: row), row.text)
        XCTAssertFalse(UITest.element("settings.server.ntfy.sh.push", in: app).exists,
                       "ntfy.sh has no push to set up")
    }
}
