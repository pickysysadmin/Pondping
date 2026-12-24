//
//  AppWiringTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// How `AppEnvironment` puts its pieces together (#108). Each piece has its
/// own suite, but those build their own copy, so they pass whatever the app
/// does with it. These run the app's own, over an in-memory store and a
/// scripted server.
@Suite("App wiring", .serialized)
@MainActor
struct AppWiringTests {

    static let suite = "ca.pickysysadmin.Pondping.appWiringTests"

    let stub = StubNtfyAPI()
    let environment: AppEnvironment
    let server: ServerSnapshot
    let alerts: SubscriptionSnapshot

    init() async throws {
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
        environment = AppEnvironment(location: .inMemory, defaultsSuite: Self.suite, makeAPI: stub.factory)
        server = try await environment.store.addServer(
            try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true
        )
        alerts = try await environment.store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func id(_ ntfyID: String) -> MessageID {
        MessageID(subscriptionID: alerts.id, ntfyID: ntfyID)
    }

    /// An hour ago, so nothing is old enough to prune.
    private static let sent = Int(Date.now.timeIntervalSince1970) - 3_600

    // MARK: - Coming to the front

    /// One that went out before the catch-up deleted an update the reader never
    /// saw, or marked it read, on every device (#99, #123).
    // THREAT-MODEL I6d
    @Test("X-4f89f83fc9: back in front, queued clears and deletes wait for their topic's catch-up",
          .timeLimit(.minutes(1)))
    func queuedRowsWaitForCatchUp() async throws {
        try await queueRows()
        let updates = [
            ntfyEvent("b", sequenceID: "a", time: Self.sent + 10), ntfyEvent("s", sequenceID: "r", time: Self.sent + 10),
        ]
        stub.pollHandler = { _ in updates }

        // As `RootView` does.
        await environment.returnToFront()
        await environment.readSync.send()

        #expect(stub.deletes.isEmpty && stub.clears.isEmpty, "the topic hasn't been caught up yet")
        stub.send(.connected)
        #expect(await eventually { !stub.deletes.isEmpty && !stub.clears.isEmpty }, "the catch-up lets them go")
        #expect(stub.deletes.map(\.sequenceID) == ["other"], "the update cancelled the other one")
        #expect(stub.clears.map(\.sequenceID) == ["read"])
        #expect(try await environment.store.message(id: id("s"))?.isRead == false)
        environment.sync.stopLive()
    }

    // THREAT-MODEL I6d
    @Test("F-aec9ed6f22: background refresh sends what it caught up on, and nothing goes out after it ends",
          .timeLimit(.minutes(1)))
    func backgroundRefreshSendsThenCloses() async throws {
        try await queueRows()

        await environment.backgroundRefresh.run()

        #expect(Set(stub.deletes.map(\.sequenceID)) == ["a", "other"])
        #expect(Set(stub.clears.map(\.sequenceID)) == ["r", "read"])
        #expect(environment.sync.holdsOutbox(of: alerts.id), "iOS may suspend the app now")
    }

    /// Two messages read and two deleted, with Sync Deletes on, all unsent.
    private func queueRows() async throws {
        environment.settings.syncsDeletes = true
        try await environment.store.upsert(
            ["a", "other", "r", "read"].map { ntfyEvent($0, time: Self.sent) },
            subscriptionID: alerts.id, advancesSyncMarker: true
        )
        try await environment.store.setRead([id("r"), id("read")], true)
        _ = try await environment.store.deleteMessages([id("a"), id("other")], sendsToServer: true)
        // Deleted a minute ago, so the undo window isn't what holds them.
        let context = ModelContext(environment.container)
        for tombstone in try context.fetch(FetchDescriptor<DeletedMessage>()) {
            tombstone.deletedAt = .now.addingTimeInterval(-60)
        }
        try context.save()
    }

    // MARK: - Leaving the front

    /// A suspended app can be ended without notice, so a delete left pending
    /// would keep its files until a relaunch (#42). iOS suspends the sockets
    /// anyway (#6). That `.inactive` does neither is checked in
    /// `scripts/check-decisions.sh` (#113).
    @Test("Leaving the app closes the undo window and stops the streams (#113)", .timeLimit(.minutes(1)))
    func leavingFinishesDeletesAndStopsStreams() async throws {
        try await environment.store.upsert(
            [ntfyEvent("a", time: Self.sent)], subscriptionID: alerts.id, advancesSyncMarker: true
        )
        await environment.sync.startLive()
        stub.send(.connected)
        #expect(await eventually { environment.sync.state(for: server.id) == .live })
        #expect(await environment.deleter.delete([id("a")], undoManager: nil))
        #expect(environment.deleter.undoable != nil)

        environment.leaveFront()

        #expect(environment.deleter.undoable == nil)
        #expect(!environment.sync.isLive)
        #expect(environment.sync.state(for: server.id) == .idle)
    }

    // MARK: - Background refresh

    /// Catch-up first, because the rest acts on what it stored. The downloads
    /// last, because they can use up the time, and awaited, or iOS suspends
    /// the app under them (#33, #89, #103).
    @Test("Background refresh catches up first and downloads last")
    func backgroundRefreshSteps() {
        let steps = environment.backgroundRefresh.steps
        #expect(steps.map(\.name) == [.catchUp, .readSync, .deleteSync, .prune, .relay, .attachments])
        #expect(steps.map(\.isAwaited) == [true, false, false, true, false, true])
    }

    // MARK: - Notification taps

    /// The handler attaches when the environment is built, after the tap that
    /// launched the app has arrived (#13).
    @Test("A tap that arrives before the app is ready is kept, in order")
    func earlyTapsAreKept() async {
        let router = NotificationRouter()
        await router.deliver(.open(id("m1")))
        await router.deliver(.markRead(id("m2")))

        var handled: [NotificationRouter.Event] = []
        router.listen { handled.append($0) }

        #expect(await eventually { handled.count == 2 })
        #expect(handled == [.open(id("m1")), .markRead(id("m2"))])
        await router.deliver(.open(id("m3")))
        #expect(handled.last == .open(id("m3")))
    }

    /// The extension fell back to "New message", so the message may not be
    /// stored yet. The reader sees the topic while it's fetched (#13).
    @Test("A tap on a generic notification opens its topic, then catches up")
    func genericTapOpensThenCatchesUp() async throws {
        let hash = try #require(server.ntfyServer).topicHash("alerts")
        let environment = environment
        let wasOpenBeforePoll = LockedCounter()
        let message = ntfyEvent("m1", time: Self.sent)
        stub.pollHandler = { _ in [message] }
        stub.pollGate = { _ in
            if await environment.openRequest != nil { _ = wasOpenBeforePoll.next() }
        }

        await environment.handle(.openHash(hash))

        let request = try #require(environment.openRequest)
        #expect(request.subscriptionID == alerts.id)
        #expect(request.ntfyID == nil)
        #expect(wasOpenBeforePoll.count == 1)
        #expect(try await environment.store.message(id: id("m1")) != nil)
    }

    /// It can run in a background launch with no window, so nothing else
    /// would reload the panes or tell the server (#13, #28).
    /// The server hears at the next catch-up (#123): an update to the same
    /// message may be waiting there.
    @Test("Mark as Read on a notification saves it, reloads, and tells the server once caught up", .timeLimit(.minutes(1)))
    func markReadFromNotification() async throws {
        try await environment.store.upsert(
            [ntfyEvent("m1", time: Self.sent), ntfyEvent("m2", time: Self.sent + 1)],
            subscriptionID: alerts.id, advancesSyncMarker: true
        )

        await environment.handle(.markRead(id("m1")))

        #expect(try await environment.store.message(id: id("m1"))?.isRead == true)
        #expect(environment.sidebar.hasLoaded)
        #expect(environment.sidebar.totalUnread == 1)
        #expect(stub.clears.isEmpty)

        await environment.sync.refresh()
        #expect(await eventually { stub.clears.map(\.sequenceID) == ["m1"] })
    }

    // MARK: - Critical alerts

    private var criticalTopics: Set<UUID> {
        get throws {
            let storage = try #require(UserDefaultsSettingsStore(suiteName: Self.suite))
            return ExtensionPreferences(storage: storage).criticalAlertTopics
        }
    }

    /// Promises in `docs/notes/13-critical-alerts.md`. An opt-in is the
    /// reader's one explicit choice, so it goes with its topic, and muting
    /// (#40) doesn't undo it.
    @Test("A critical-alerts opt-in survives muting and goes with its topic (#15)")
    func criticalOptInFollowsTopic() async throws {
        let kept = try await environment.store.addSubscription(topic: "kept", serverID: server.id)
        let preferences = ExtensionPreferences(storage: try #require(UserDefaultsSettingsStore(suiteName: Self.suite)))
        preferences.setCriticalAlerts(true, subscriptionID: alerts.id)
        preferences.setCriticalAlerts(true, subscriptionID: kept.id)

        await environment.setMuted(true, subscriptionID: alerts.id)
        #expect(try criticalTopics == [alerts.id, kept.id])

        try await environment.subscriptionManager.unsubscribe(id: alerts.id)
        #expect(try criticalTopics == [kept.id])
    }

    @Test("A failed sidebar load drops no critical-alerts opt-in (#15)")
    func failedLoadKeepsCriticalOptIns() {
        #expect(AppEnvironment.criticalAlertTopicsToKeep(sections: [], loadFailure: "The store is busy.") == nil)
        #expect(AppEnvironment.criticalAlertTopicsToKeep(sections: [], loadFailure: nil) == [])
    }
}
