//
//  WelcomeTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// When the first launch's welcome counts as finished, which is what lets a
/// launch ask for notification permission (#13, #110). The sheet closing
/// after a link added a server is `PondpingUITests/OnboardingTests`.
@Suite("Welcome")
struct WelcomeTests {

    private let defaults: UserDefaults

    init() throws {
        let suite = "ca.pickysysadmin.Pondping.welcomeTests"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    /// An install that added its server from a link before the fix (#110).
    @Test("A launch with a server and no welcome counts the welcome as finished")
    func launchWithServerFinishesWelcome() async throws {
        let environment = AppEnvironment(location: .inMemory, defaults: defaults)
        _ = try await environment.store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        #expect(!environment.hasSeenWelcome)

        await environment.prepareStore()

        #expect(environment.hasSeenWelcome)
        #expect(defaults.bool(forKey: AppEnvironment.welcomeSeenKey))
        #expect(!environment.shouldShowWelcome)
        #expect(!environment.hasServerBeforeWelcome, "the launch asks, so the window mustn't ask as well")
    }

    @Test("A first launch with no servers still shows the welcome, and doesn't ask before it")
    func firstLaunchShowsWelcome() async {
        let environment = AppEnvironment(location: .inMemory, defaults: defaults)

        await environment.prepareStore()

        #expect(environment.shouldShowWelcome)
        #expect(!environment.hasSeenWelcome)
        #expect(!environment.hasServerBeforeWelcome)
    }

    @Test("A server added after launch, before the welcome, makes the prompt due once")
    func serverAddedAfterLaunch() async throws {
        let environment = AppEnvironment(location: .inMemory, defaults: defaults)
        await environment.prepareStore()
        _ = try await environment.store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        await environment.sidebar.load()
        #expect(environment.hasServerBeforeWelcome)

        await environment.finishWelcome()

        #expect(!environment.hasServerBeforeWelcome)
        #expect(defaults.bool(forKey: AppEnvironment.welcomeSeenKey))
    }
}
