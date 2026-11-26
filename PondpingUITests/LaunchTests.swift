//
//  LaunchTests.swift
//  PondpingUITests
//

import XCTest

/// Launch coverage for the #2 placeholder. #5 replaces the assertion with the
/// split-view shell's sidebar.
///
/// `nonisolated` because the project sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`,
/// which would otherwise clash with `XCTestCase`'s nonisolated overrides. Individual
/// tests opt back into the main actor where they drive the UI.
nonisolated final class LaunchTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunchesIntoPlaceholder() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["root.placeholder"].waitForExistence(timeout: 10))
    }
}
