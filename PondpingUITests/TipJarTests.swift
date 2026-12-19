//
//  TipJarTests.swift
//  PondpingUITests
//

import XCTest

/// The support screen (#65), always against `FakeTipStore`. UI tests never
/// reach StoreKit, so the purchase sheet itself isn't covered here.
nonisolated final class TipJarTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testButtonIsAbsentWithNoOffers() throws {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app))

        // The row just after where the button would be, the last in the form.
        // From there a search for the button scrolls past the end and back
        // before giving up.
        XCTAssertTrue(UITest.scrollTo("settings.about.acknowledgements", in: app))
        XCTAssertFalse(UITest.scrollTo("settings.about.support", in: app, attempts: 3))
    }

    @MainActor
    func testButtonOpensTheScreenAndARowReachesTheThankYou() throws {
        let app = UITest.launch(extra: [UITest.tipOffers])
        XCTAssertTrue(UITest.openSettings(in: app))

        XCTAssertTrue(UITest.scrollTo("settings.about.support", in: app))
        UITest.element("settings.about.support", in: app).tapOrClick()

        let row = UITest.element("support.tip.small", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The support screen did not open")
        XCTAssertFalse(UITest.element("support.status", in: app).exists)

        row.tapOrClick()
        XCTAssertTrue(UITest.element("support.status", in: app).waitForExistence(timeout: 10))

        UITest.element("support.done", in: app).tapOrClick()
        XCTAssertTrue(
            UITest.element("settings.about.support", in: app).waitForExistence(timeout: 10),
            "Done did not return to Settings"
        )
    }
}
