//
//  AppEnvironment.swift
//  Pondping
//

import Foundation
import Observation
import SwiftData

/// Owns the `ModelContainer` and the one `SwiftDataStore` over it (#4).
///
/// Pondscroll's `AppEnvironment` is the model. This one starts with only the
/// persistence half. #5 and #6 add the view models and sync that hang off the
/// store.
@MainActor
@Observable
final class AppEnvironment {

    /// Passed by the UI test runner. Swaps in an in-memory container so a run
    /// can't touch the store on the device, or the extension's view of it.
    static let uiTestingArgument = "-PondpingUITesting"

    /// True when this process is the unit-test host rather than the app. The
    /// unit tests run inside the app, so `@main` builds an environment first.
    /// It must not open the real App Group store, or the tests would share it
    /// with whatever the simulator's copy of Pondping last wrote.
    private static var isHostingTests: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    let container: ModelContainer
    let store: SwiftDataStore
    let isUITesting: Bool

    /// Set when the App Group store couldn't be opened and an in-memory one was
    /// substituted. Surfaced rather than swallowed: running on a store that
    /// vanishes at quit would otherwise look like a sync bug forever. #5 shows
    /// it.
    let startupFailure: String?

    init(location: PondpingSchema.Location? = nil) {
        let uiTesting = ProcessInfo.processInfo.arguments.contains(Self.uiTestingArgument)
        self.isUITesting = uiTesting

        let wanted = location ?? ((uiTesting || Self.isHostingTests) ? .inMemory : .appGroup)
        var failure: String?
        let built: ModelContainer
        do {
            built = try PondpingSchema.container(wanted)
        } catch {
            failure = "Pondping couldn't open its message store, so nothing will be kept "
                + "after you quit. (\(error.localizedDescription))"
            guard let fallback = try? PondpingSchema.container(.inMemory) else {
                fatalError("The Pondping schema is invalid: \(error)")
            }
            built = fallback
        }
        self.container = built
        self.startupFailure = failure
        self.store = SwiftDataStore(modelContainer: built)
    }

    /// Seeds the UI-test corpus when the runner asked for it.
    ///
    /// Both arguments are required. `-PondpingUITesting` is what makes the
    /// container in-memory, and seeding without it would write the real store.
    func seedUITestFixtureIfRequested() async {
        guard isUITesting, UITestFixture.isRequested else { return }
        await UITestFixture.seed(into: store)
    }
}
