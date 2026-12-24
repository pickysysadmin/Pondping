//
//  SlowRelayTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// A relay that's slow, rate-limiting or failing holds up nothing but its own
/// registration (#102). Named after the audit's finding ids.
@Suite("A slow relay", .serialized)
@MainActor
struct SlowRelayTests {

    nonisolated static let relay = URL(string: "https://relay.example.com")!
    nonisolated static let newRelay = URL(string: "https://own-relay.example.org")!
    static let token = PushRegistrarTests.token
    static let newToken = Data(repeating: 0x02, count: 32)

    init() { StubURLProtocol.reset() }

    /// What the relay in use answers a `PUT` with, changed mid-test.
    nonisolated final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: StubExchange
        init(_ value: StubExchange) { self.value = value }
        var exchange: StubExchange {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// The registrar's retry wait: long, and counted, so a test can tell that
    /// something returned during it rather than after it.
    nonisolated final class RetryWait: Sendable {
        let started = LockedCounter()
        let finished = LockedCounter()

        func callAsFunction(_: Duration) async throws {
            _ = started.next()
            try await Task.sleep(for: .seconds(20))
            _ = finished.next()
        }
        var isWaiting: Bool { started.count > 0 && finished.count == 0 }
    }

    nonisolated private static let tooMany = StubExchange(status: 429, headers: ["Retry-After": "300"])

    private final class Setting { var url = SlowRelayTests.relay }

    private func registrar(
        _ store: SwiftDataStore, setting: Setting = Setting(), storage: InMemorySettingsStore? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
        now: @escaping () -> Date = Date.init
    ) -> PushRegistrar {
        let session = StubURLProtocol.makeSession()
        return PushRegistrar(
            subscriptions: store,
            relayURL: { setting.url },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: sleep,
            storage: storage,
            now: now
        )
    }

    private func subscribedStore() async throws -> SwiftDataStore {
        let store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        try await subscribe(store)
        return store
    }

    private func subscribe(_ store: SwiftDataStore) async throws {
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        _ = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func addTopic(_ name: String, to store: SwiftDataStore) async throws -> SubscriptionSnapshot {
        let server = try #require(try await store.servers().first)
        return try await store.addSubscription(topic: name, serverID: server.id)
    }

    private func environment(_ wait: RetryWait, now: @escaping () -> Date = Date.init) throws -> AppEnvironment {
        return AppEnvironment(location: .inMemory, defaultsSuite: "ca.pickysysadmin.Pondping.slowRelayTests", makePush: { store in
            self.registrar(store, sleep: { try await wait($0) }, now: now)
        })
    }

    private func log() -> [String] {
        StubURLProtocol.requests.map { "\($0.method) \($0.url.host() ?? "")" }
    }

    private struct Body: Decodable {
        let token: String
        let hashes: [String]?
    }

    private func bodies(_ method: String) throws -> [Body] {
        try StubURLProtocol.requests.filter { $0.method == method }
            .map { try JSONDecoder().decode(Body.self, from: try #require($0.body)) }
    }

    // MARK: The app

    // THREAT-MODEL I6b
    @Test("F-910324437d: a refresh and its reload finish while the relay is rate-limiting", .timeLimit(.minutes(1)))
    func f_910324437d_reloadDoesNotWaitForRelay() async throws {
        let answer = Answer(.status(204))
        StubURLProtocol.install { _ in answer.exchange }
        let wait = RetryWait()
        let environment = try environment(wait)
        try await subscribe(environment.store)
        await environment.push.didRegister(deviceToken: Self.token)
        _ = try await addTopic("backups", to: environment.store)
        answer.exchange = Self.tooMany

        await environment.sync.refresh()

        #expect(wait.finished.count == 0, "the refresh waited for the relay")
        #expect(await eventually { wait.isWaiting }, "the reload still told the relay")
        // The next reload isn't held up either.
        await environment.sync.refresh()
        #expect(wait.finished.count == 0)
    }

    // THREAT-MODEL I6b
    @Test("X-37a0470b3d / X-fe96c6fd77: coming back to the app doesn't wait for the relay", .timeLimit(.minutes(1)))
    func x_37a0470b3d_returningDoesNotWaitForRelay() async throws {
        let answer = Answer(PushRegistrarTests.overCapacity(retryAfter: 0))
        StubURLProtocol.install { _ in answer.exchange }
        let wait = RetryWait()
        let environment = try environment(wait)
        try await subscribe(environment.store)
        await environment.push.didRegister(deviceToken: Self.token)
        answer.exchange = Self.tooMany

        // `RootView` opens the live streams once this returns.
        await environment.didBecomeActive()

        #expect(wait.finished.count == 0, "the streams waited for the relay")
        #expect(await eventually { wait.isWaiting }, "the relay was still asked")
    }

    /// Takes `relayLimit` (10 s), all of it idle.
    // THREAT-MODEL I6b
    @Test("X-5c1e643780: background refresh reaches its last step while the relay is rate-limiting",
          .timeLimit(.minutes(1)))
    func x_5c1e643780_backgroundRefreshMovesOn() async throws {
        let answer = Answer(.status(204))
        StubURLProtocol.install { _ in answer.exchange }
        let wait = RetryWait()
        var clock = Date.now
        let environment = try environment(wait, now: { clock })
        try await subscribe(environment.store)
        await environment.push.didRegister(deviceToken: Self.token)
        answer.exchange = Self.tooMany

        // Stale, so it's sent.
        clock = clock.addingTimeInterval(PushRegistrar.staleAfter + 1)
        await environment.backgroundRefresh.run()

        #expect(wait.isWaiting, "the refresh waited for the relay")
    }

    // MARK: The push check

    // THREAT-MODEL I6b
    @Test("X-fa65bce1c6: the push check's deadline works while a registration is waiting to retry",
          .timeLimit(.minutes(1)))
    func x_fa65bce1c6_checkGivesUpDuringAnotherSend() async throws {
        StubURLProtocol.install { _ in Self.tooMany }
        let wait = RetryWait()
        let registrar = registrar(try await subscribedStore(), sleep: { try await wait($0) })
        let running = Task { await registrar.didRegister(deviceToken: Self.token) }
        #expect(await eventually { wait.isWaiting })

        await #expect(throws: URLError.self) {
            try await withDeadline(.milliseconds(200)) { await registrar.addTemporaryHash(String(repeating: "c", count: 64)) }
        }
        #expect(wait.isWaiting, "the check waited for the relay")
        running.cancel()
    }

    @Test("X-fb25c491d4: a check that gives up doesn't abort the send it started", .timeLimit(.minutes(1)))
    func x_fb25c491d4_checkLeavesSendRunning() async throws {
        let answer = Answer(.status(204))
        StubURLProtocol.install { _ in answer.exchange }
        let registrar = registrar(try await subscribedStore(), sleep: { _ in try await Task.sleep(for: .milliseconds(600)) })
        await registrar.didRegister(deviceToken: Self.token)
        answer.exchange = .status(503)

        await #expect(throws: URLError.self) {
            try await withDeadline(.milliseconds(200)) { await registrar.addTemporaryHash(String(repeating: "c", count: 64)) }
        }
        answer.exchange = .status(204)
        #expect(await eventually { registrar.status == .registered(topicCount: 1) })
        #expect(StubURLProtocol.requests.count == 3)
    }

    // MARK: Old relays

    @Test("X-f1919b4614: moving to another relay ends the wait for the old one's Retry-After", .timeLimit(.minutes(1)))
    func x_f1919b4614_moveEndsRetryWait() async throws {
        StubURLProtocol.install { $0.url.host() == Self.relay.host() ? Self.tooMany : .status(204) }
        let wait = RetryWait()
        let setting = Setting()
        let registrar = registrar(try await subscribedStore(), setting: setting, sleep: { try await wait($0) })
        let running = Task { await registrar.didRegister(deviceToken: Self.token) }
        #expect(await eventually { wait.isWaiting })

        setting.url = Self.newRelay
        await registrar.relayURLDidChange()
        await running.value

        #expect(wait.finished.count == 0)
        #expect(log().prefix(2) == ["PUT relay.example.com", "PUT own-relay.example.org"])
        #expect(registrar.status == .registered(topicCount: 1))
    }

    // THREAT-MODEL I6b
    @Test("X-f1919b4614: an old relay that never answers its DELETE holds up no registration", .timeLimit(.minutes(1)))
    func x_f1919b4614_deleteRunsBesideRegistration() async throws {
        StubURLProtocol.install { $0.method == "DELETE" ? StubExchange(holdsOpen: true) : .status(204) }
        let setting = Setting()
        let store = try await subscribedStore()
        let registrar = registrar(store, setting: setting)
        await registrar.didRegister(deviceToken: Self.token)
        let start = ContinuousClock.now
        setting.url = Self.newRelay
        await registrar.relayURLDidChange()
        #expect(log().prefix(2) == ["PUT relay.example.com", "PUT own-relay.example.org"])
        #expect(await eventually { log().last == "DELETE relay.example.com" })

        _ = try await addTopic("backups", to: store)
        await registrar.storeDidChange()
        #expect(log().last == "PUT own-relay.example.org")
        #expect(registrar.status == .registered(topicCount: 2))
        // The `DELETE` ends by itself at `RelayClient.deadline`, 30 s.
        #expect(ContinuousClock.now - start < .seconds(15), "the registration waited for the DELETE")
    }

    @Test("Moving back to a relay waits for its DELETE, which would otherwise undo the PUT (#85)",
          .timeLimit(.minutes(1)))
    func movingBackWaitsForDelete() async throws {
        StubURLProtocol.install { $0.method == "DELETE" ? StubExchange(holdsOpen: true) : .status(204) }
        let setting = Setting()
        let registrar = registrar(try await subscribedStore(), setting: setting)
        await registrar.didRegister(deviceToken: Self.token)
        setting.url = Self.newRelay
        await registrar.relayURLDidChange()
        #expect(await eventually { log().last == "DELETE relay.example.com" })

        setting.url = Self.relay
        let back = Task { await registrar.relayURLDidChange() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(log().last == "DELETE relay.example.com", "the PUT overtook the DELETE")
        back.cancel()
    }

    @Test("An old relay that's over capacity with Retry-After: 0 isn't asked again at once (#102)",
          .timeLimit(.minutes(1)))
    func overCapacityDeleteDoesNotLoop() async throws {
        StubURLProtocol.install {
            $0.method == "DELETE" ? PushRegistrarTests.overCapacity(retryAfter: 0) : .status(204)
        }
        let setting = Setting()
        let registrar = registrar(try await subscribedStore(), setting: setting)
        await registrar.didRegister(deviceToken: Self.token)
        setting.url = Self.newRelay
        await registrar.relayURLDidChange()
        try await Task.sleep(for: .milliseconds(300))
        #expect(log().filter { $0.hasPrefix("DELETE") }.count == 1)
    }

    // THREAT-MODEL I26a
    @Test("F-2e741c7bba: an old relay's DELETE names the token it was given, not a newer one")
    func f_2e741c7bba_deleteNamesRegisteredToken() async throws {
        StubURLProtocol.install { $0.method == "DELETE" ? .status(503) : .status(204) }
        let setting = Setting()
        let storage = InMemorySettingsStore()
        let store = try await subscribedStore()
        let first = registrar(store, setting: setting, storage: storage)
        await first.didRegister(deviceToken: Self.token)
        setting.url = Self.newRelay
        await first.relayURLDidChange()
        await first.waitForUnregisters()

        // APNs gives a new token at the next launch.
        StubURLProtocol.install { _ in .status(204) }
        let second = registrar(store, setting: setting, storage: storage)
        await second.didRegister(deviceToken: Self.newToken)
        await second.waitForUnregisters()

        #expect(log() == ["PUT own-relay.example.org", "DELETE relay.example.com"])
        #expect(try bodies("PUT").map(\.token) == [Self.newToken.hexString])
        #expect(try bodies("DELETE").map(\.token) == [Self.token.hexString])
        #expect(RelayRecordsTests.oldRelays(storage).isEmpty)
    }

    // THREAT-MODEL I26a
    @Test("F-2e741c7bba: a relay that was never sent a token gets no DELETE, and a queue from before #102 is dropped")
    func f_2e741c7bba_noTokenNoDelete() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let setting = Setting()
        let storage = InMemorySettingsStore(strings: [
            RelayRecords.OldKey.pendingUnregisters: #"[{"url":"https://older.example.com","since":800000000}]"#,
        ])
        let registrar = registrar(try await subscribedStore(), setting: setting, storage: storage)
        setting.url = Self.newRelay
        await registrar.relayURLDidChange()
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.waitForUnregisters()
        #expect(log() == ["PUT own-relay.example.org"])
    }

    // MARK: Failed sends

    @Test("X-fb25c491d4: a send that failed goes again when the app comes to the front")
    func x_fb25c491d4_failedSendIsRetried() async throws {
        let answer = Answer(.status(204))
        StubURLProtocol.install { _ in answer.exchange }
        let store = try await subscribedStore()
        let registrar = registrar(store)
        await registrar.didRegister(deviceToken: Self.token)
        #expect(await !registrar.retryIfDue(), "nothing owed")

        let topic = try #require(try await store.subscriptions().first)
        try await store.deleteSubscription(id: topic.id)
        answer.exchange = .status(503)
        await registrar.storeDidChange()
        #expect(registrar.status == .failed("The relay answered 503."))

        answer.exchange = .status(204)
        #expect(await registrar.retryIfDue())
        #expect(try bodies("PUT").last?.hashes == [])
        #expect(registrar.status == .registered(topicCount: 0))
        #expect(await !registrar.retryIfDue(), "paid off")
    }

    @Test("X-fb25c491d4: a set that matches the last accepted one is sent after a PUT whose answer was lost")
    func x_fb25c491d4_unknownOutcomeIsNotSkipped() async throws {
        let answer = Answer(.status(204))
        StubURLProtocol.install { _ in answer.exchange }
        let store = try await subscribedStore()
        let registrar = registrar(store)
        await registrar.didRegister(deviceToken: Self.token)

        // The relay may have applied this one: only its answer is missing.
        let extra = try await addTopic("backups", to: store)
        answer.exchange = StubExchange(failure: .networkConnectionLost)
        await registrar.storeDidChange()

        answer.exchange = .status(204)
        try await store.deleteSubscription(id: extra.id)
        let before = StubURLProtocol.requests.count
        await registrar.storeDidChange()
        #expect(StubURLProtocol.requests.count == before + 1)
        #expect(try bodies("PUT").last?.hashes?.count == 1)
    }

    @Test("A registration the relay calls a bug isn't sent again each time the app comes to the front (#102)")
    func rejectedIsNotOwed() async throws {
        StubURLProtocol.install { _ in .status(400) }
        let registrar = registrar(try await subscribedStore())
        await registrar.didRegister(deviceToken: Self.token)
        #expect(await !registrar.retryIfDue())
        #expect(StubURLProtocol.requests.count == 1)
    }
}
