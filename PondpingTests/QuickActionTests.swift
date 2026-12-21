//
//  QuickActionTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The Home Screen icon's Mark All as Read (#94). The menu itself, and the
/// system handing the choice to the scene, are `PondpingUITests/QuickActionTests`.
@Suite("Home Screen quick actions")
struct QuickActionTests {

    #if !os(macOS)
    /// A type only one side knows would give an item that opens the app and
    /// does nothing.
    @Test("Every item in the Info.plist is an action the app knows, and the other way round")
    func plistMatchesActions() throws {
        let items = try #require(Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [[String: Any]])
        let types = items.compactMap { $0["UIApplicationShortcutItemType"] as? String }
        #expect(types.count == items.count)
        #expect(types.compactMap(QuickAction.init(rawValue:)) == [.markAllRead])
    }
    #endif

    /// The environment as a cold launch leaves it: nothing has loaded the
    /// sidebar, and no window is watching it.
    @Test("Marks every topic read, muted ones included, before anything else has loaded")
    func marksEverythingOnColdLaunch() async throws {
        let defaults = try #require(UserDefaults(suiteName: "ca.pickysysadmin.Pondping.quickActionTests"))
        let environment = AppEnvironment(location: .inMemory, defaults: defaults)
        let store = environment.store
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let topic = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let muted = try await store.addSubscription(topic: "noisy", serverID: server.id)
        try await store.setMuted(true, subscriptionID: muted.id)
        try await store.upsert(Sample.messages(3), subscriptionID: topic.id, advancesSyncMarker: true)
        try await store.upsert(Sample.messages(2), subscriptionID: muted.id, advancesSyncMarker: true)
        #expect(!environment.sidebar.hasLoaded)

        await environment.markEverythingRead()

        #expect(try await store.unreadCounts().total == 0)
        #expect(environment.sidebar.hasLoaded)
        #expect(environment.sidebar.totalUnread == 0)
        #expect(try await store.lastReadMarker(for: topic.id)?.messageID == "m2")
    }
}
