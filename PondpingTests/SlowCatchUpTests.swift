//
//  SlowCatchUpTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// When Settings says a server was slow to respond, and when it stops (#111).
///
/// The engine's deadline is 1 s here, so slow is anything over 0.5 s.
@MainActor
@Suite("Slow catch-up", .timeLimit(.minutes(1)))
struct SlowCatchUpTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let serverTime = ServerTime()
    let engine: SyncEngine
    let server: ServerSnapshot
    let topic: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        topic = try await store.addSubscription(topic: "alerts", serverID: server.id)
        engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            serverDeadline: .seconds(1), serverTime: serverTime
        )
    }

    private func answerSlowly(thenFail: Bool = false) {
        stub.pollGate = { _ in
            try await Task.sleep(for: .milliseconds(700))
            if thenFail { throw URLError(.timedOut) }
        }
    }

    private func answerQuickly() {
        stub.pollGate = { _ in }
    }

    @Test("A slow refresh shows its time, failed or not, and the next quick one removes it", arguments: [false, true])
    func refresh(fails: Bool) async throws {
        answerSlowly(thenFail: fails)
        await engine.refresh()
        #expect(try #require(engine.slowCatchUps[server.id]) >= .milliseconds(700))

        answerQuickly()
        await engine.refresh()
        #expect(engine.slowCatchUps.isEmpty)
    }

    @Test("A background refresh neither shows it nor removes it, on iOS or the Mac", arguments: [true, false])
    func backgroundRefresh(isShort: Bool) async throws {
        serverTime.isShort = isShort
        answerSlowly()
        await engine.refreshUntilCancelled()
        #expect(engine.slowCatchUps.isEmpty)

        await engine.refresh()
        let shown = try #require(engine.slowCatchUps[server.id])
        answerQuickly()
        await engine.refreshUntilCancelled()
        #expect(engine.slowCatchUps[server.id] == shown)
    }

    @Test("The catch-up when a stream connects counts too")
    func stream() async throws {
        answerSlowly()
        await engine.startLive()
        stub.send(.connected)
        #expect(await eventually { engine.slowCatchUps[server.id] != nil })

        answerQuickly()
        stub.send(.disconnected(URLError(.networkConnectionLost), retryIn: .seconds(1)))
        stub.send(.connected)
        #expect(await eventually { engine.slowCatchUps.isEmpty })
        engine.stopLive()
    }

    @Test("A removed server's time is forgotten")
    func removed() async throws {
        engine.noteCatchUp(of: server.id, took: .seconds(48))
        _ = try await store.deleteServer(id: server.id)
        await engine.reconnect(serverID: server.id)
        #expect(engine.slowCatchUps.isEmpty)
    }

    @Test("In the app, slow is over 10 seconds")
    func threshold() {
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory
        )
        engine.noteCatchUp(of: server.id, took: .seconds(10))
        #expect(engine.slowCatchUps.isEmpty)
        engine.noteCatchUp(of: server.id, took: .seconds(11))
        #expect(engine.slowCatchUps == [server.id: .seconds(11)])
    }

    @Test("The words give the time, with the units in full for VoiceOver")
    func text() {
        let english = Locale(identifier: "en_US")
        #expect(SettingsView.slowText(.milliseconds(48_200), locale: english) == "Slow to respond: last catch-up took 48 sec")
        #expect(SettingsView.slowText(.seconds(95), width: .wide, locale: english)
            == "Slow to respond: last catch-up took 1 minute, 35 seconds")
    }
}
