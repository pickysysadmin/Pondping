//
//  AppInfoTests.swift
//  PondpingTests
//

import Testing
@testable import Pondping

/// The trivial test that proves `scripts/run-tests.sh unit` wiring works (#2).
/// Delete it once real suites exist.
@Suite("App info")
struct AppInfoTests {

    @Test("The app knows its own name")
    func appName() {
        #expect(AppInfo.name == "Pondping")
    }
}
