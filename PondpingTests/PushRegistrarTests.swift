//
//  PushRegistrarTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The relay client and the registrar that keeps the relay in step (#12).
/// Serialised, because `StubURLProtocol` is shared state.
@Suite("Relay registration", .serialized)
@MainActor
struct PushRegistrarTests {

    static let relay = URL(string: "https://relay.example.com")!
    static let token = Data([0xAB, 0xCD] + Array(repeating: 0x01, count: 30))

    let store: SwiftDataStore
    let server: ServerSnapshot

    init() async throws {
        StubURLProtocol.reset()
        store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        _ = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func registrar(relayURL: @escaping @MainActor () -> URL = { PushRegistrarTests.relay }) -> PushRegistrar {
        let session = StubURLProtocol.makeSession()
        return PushRegistrar(
            subscriptions: store,
            relayURL: relayURL,
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: { _ in }
        )
    }

    private struct SentBody: Decodable, Equatable {
        let token: String
        let platform: String?
        let env: String?
        let hashes: [String]?
    }

    private func bodies() -> [SentBody] {
        StubURLProtocol.requests.compactMap { $0.body.flatMap { try? JSONDecoder().decode(SentBody.self, from: $0) } }
    }

    // THREAT-MODEL I26
    @Test("A token registers every relay topic's hash, and nothing else about the device")
    func registersOnToken() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.method == "PUT")
        #expect(request.url.absoluteString == "https://relay.example.com/v1/registrations")
        let body = try #require(request.body)
        let keys = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any]).keys.sorted()
        #expect(keys == ["env", "hashes", "platform", "token"])
        let sent = try #require(bodies().first)
        #expect(sent.token == "abcd" + String(repeating: "01", count: 30))
        #expect(sent.hashes == [RelayTargetsTests.alertsHash])
        #expect(sent.env == "sandbox")
        #expect(sent.platform == RelayRegistration.Platform.current.rawValue)
        #expect(registrar.status == .registered(topicCount: 1))
    }

    @Test("An unchanged set isn't sent again; a new subscription is")
    func sendsOnlyChanges() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.storeDidChange()
        #expect(StubURLProtocol.requests.count == 1)

        _ = try await store.addSubscription(topic: "backups", serverID: server.id)
        await registrar.storeDidChange()
        #expect(StubURLProtocol.requests.count == 2)
        #expect(bodies().last?.hashes?.count == 2)
    }

    @Test("Muting a topic re-registers without its hash, and unmuting puts it back (#40)")
    func muteFollowsRegistration() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let backups = try await store.addSubscription(topic: "backups", serverID: server.id)
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        let both = try #require(bodies().last?.hashes)
        #expect(both.count == 2)

        try await store.setMuted(true, subscriptionID: backups.id)
        await registrar.storeDidChange()
        #expect(bodies().last?.hashes == [RelayTargetsTests.alertsHash])
        #expect(registrar.status == .registered(topicCount: 1))

        try await store.setMuted(false, subscriptionID: backups.id)
        await registrar.storeDidChange()
        #expect(bodies().last?.hashes == both)
        #expect(StubURLProtocol.requests.count == 3)
    }

    @Test("Unsubscribing from the last topic sends an empty set, which unregisters")
    func emptySetUnregisters() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        for subscription in try await store.subscriptions() {
            try await store.deleteSubscription(id: subscription.id)
        }
        await registrar.storeDidChange()
        #expect(bodies().last?.hashes == [])
        #expect(registrar.status == .registered(topicCount: 0))
    }

    @Test("The push check's hash rides along with the topics, first, and comes back out (#13)")
    func temporaryHash() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        let checkHash = String(repeating: "c", count: 64)

        #expect(await registrar.addTemporaryHash(checkHash))
        #expect(bodies().last?.hashes == [checkHash, RelayTargetsTests.alertsHash])
        #expect(registrar.status == .registered(topicCount: 1), "the check isn't counted as a topic")

        await registrar.removeTemporaryHash(checkHash)
        #expect(bodies().last?.hashes == [RelayTargetsTests.alertsHash])
    }

    @Test("Without a token, or with a relay that refuses, the check's hash isn't registered (#13)")
    func temporaryHashFails() async {
        StubURLProtocol.install { _ in .status(400) }
        let registrar = registrar()
        #expect(await !registrar.addTemporaryHash(String(repeating: "c", count: 64)))
        await registrar.didRegister(deviceToken: Self.token)
        #expect(await !registrar.addTemporaryHash(String(repeating: "c", count: 64)))
    }

    @Test("Background refresh re-registers only when the last success is a week old (#13)")
    func keepFresh() async throws {
        StubURLProtocol.install { _ in .status(204) }
        let storage = InMemorySettingsStore()
        var clock = TestDate.reference
        let session = StubURLProtocol.makeSession()
        let registrar = PushRegistrar(
            subscriptions: store,
            relayURL: { Self.relay },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: { _ in },
            storage: storage,
            now: { clock }
        )
        #expect(registrar.isRegistrationStale, "never registered")
        await registrar.didRegister(deviceToken: Self.token)
        #expect(!registrar.isRegistrationStale)

        await registrar.keepFresh(registerForRemote: {})
        #expect(StubURLProtocol.requests.count == 1, "fresh: nothing sent")

        clock = clock.addingTimeInterval(PushRegistrar.staleAfter + 1)
        #expect(registrar.isRegistrationStale)
        await registrar.keepFresh(registerForRemote: {})
        #expect(StubURLProtocol.requests.count == 2)
        #expect(!registrar.isRegistrationStale)
    }

    @Test("A background launch with no token asks APNs and registers when it comes (#13)")
    func keepFreshWithoutToken() async throws {
        StubURLProtocol.install { _ in .status(204) }
        // A real wait for the token's timeout, so it can't fire first.
        let session = StubURLProtocol.makeSession()
        let registrar = PushRegistrar(
            subscriptions: store,
            relayURL: { Self.relay },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: { try await Task.sleep(for: min($0, .seconds(2))) }
        )
        await registrar.keepFresh(registerForRemote: {
            Task { await registrar.didRegister(deviceToken: Self.token) }
        })
        #expect(StubURLProtocol.requests.count == 1)
        #expect(registrar.status == .registered(topicCount: 1))
    }

    @Test("Nothing is sent before APNs gives a token")
    func waitsForToken() async {
        StubURLProtocol.install { _ in .status(204) }
        let registrar = registrar()
        await registrar.storeDidChange()
        #expect(StubURLProtocol.requests.isEmpty)
        #expect(registrar.status == .waitingForToken)
    }

    @Test("429 and 5xx are retried")
    func retries() async {
        StubURLProtocol.installSequence([
            StubExchange(status: 429, headers: ["Retry-After": "1"]),
            .status(503),
            .status(204),
        ])
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 3)
        #expect(registrar.status == .registered(topicCount: 1))
    }

    /// F-090cf8c398 and F-6e2248da43 (#46), one defect reported twice: a
    /// `Retry-After` of NaN or a huge negative number reached
    /// `Duration.seconds` and trapped, at every launch.
    @Test("F-090cf8c398 / F-6e2248da43: a 429 with a nonsense Retry-After is retried, not a crash (#46)",
          arguments: ["nan", "-nan", "inf", "-inf", "-1e30", "1e30", "1e300", "-1", "", " ", "soon"])
    func nonsenseRetryAfterRetried(_ header: String) async {
        StubURLProtocol.installSequence([
            StubExchange(status: 429, headers: ["Retry-After": header]),
            .status(204),
        ])
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 2)
        #expect(registrar.status == .registered(topicCount: 1))
    }

    @Test("F-090cf8c398: Retry-After is kept only as a finite number of zero or more (#46)")
    func retryAfterParsing() {
        #expect(RelayClient.retryAfter("120") == 120)
        #expect(RelayClient.retryAfter("0") == 0)
        #expect(RelayClient.retryAfter(nil) == nil)
        for header in ["nan", "inf", "-inf", "-1e30", "-1", "Wed, 21 Oct 2026 07:28:00 GMT"] {
            #expect(RelayClient.retryAfter(header) == nil, "\(header)")
        }
    }

    @Test("F-6e2248da43: the 429 wait is the retry delay at least, five minutes at most, and never traps (#46)")
    func rateLimitDelayClamps() {
        let floor = Duration.seconds(5)
        #expect(PushRegistrar.rateLimitDelay(retryAfter: 60, atLeast: floor) == .seconds(60))
        #expect(PushRegistrar.rateLimitDelay(retryAfter: 1, atLeast: floor) == floor)
        #expect(PushRegistrar.rateLimitDelay(retryAfter: 1e300, atLeast: floor) == .seconds(300))
        #expect(PushRegistrar.rateLimitDelay(retryAfter: nil, atLeast: floor) == floor)
        for value in [TimeInterval.nan, .infinity, -.infinity, -1e30] {
            #expect(PushRegistrar.rateLimitDelay(retryAfter: value, atLeast: floor) == floor)
        }
    }

    /// The relay's `503 over_capacity`: the day's registration budget is
    /// spent, and `Retry-After` points at 00:00 UTC (#37).
    nonisolated static func overCapacity(retryAfter: Int = 3600) -> StubExchange {
        StubExchange(
            status: 503,
            headers: ["Retry-After": "\(retryAfter)", "Content-Type": "application/json"],
            chunks: [Data(#"{"error":"over_capacity","message":"x"}"#.utf8)]
        )
    }

    /// A registrar on a clock the test moves, for the capacity wait (#37).
    private final class Clock { var now = TestDate.reference }

    private func clockedRegistrar(_ clock: Clock, storage: InMemorySettingsStore? = nil) -> PushRegistrar {
        let session = StubURLProtocol.makeSession()
        return PushRegistrar(
            subscriptions: store,
            relayURL: { Self.relay },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: { _ in },
            storage: storage,
            now: { clock.now }
        )
    }

    @Test("503 over_capacity isn't retried, and reads as calm, not a failure (#37)")
    func overCapacityNotRetried() async {
        StubURLProtocol.install { _ in Self.overCapacity() }
        let clock = Clock()
        let registrar = clockedRegistrar(clock)
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 1)
        let retryAt = clock.now.addingTimeInterval(3600)
        #expect(registrar.status == .atCapacity(stillRegistered: false, retryAt: retryAt))
        let message = registrar.status.problem(now: clock.now)
        #expect(message?.hasPrefix("The relay is at capacity today, so new topics won't get notifications yet.") == true)
        #expect(message?.contains(retryAt.formatted(date: .omitted, time: .shortened)) == true)
        #expect(message?.contains("503") == false)
    }

    @Test("At capacity with nothing new to register, notifications keep working; a new topic doesn't yet (#37)")
    func overCapacityKeepsRegistration() async throws {
        StubURLProtocol.installSequence([.status(204), Self.overCapacity(), Self.overCapacity()])
        let clock = Clock()
        let registrar = clockedRegistrar(clock)
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.sync(force: true)
        #expect(registrar.status == .atCapacity(stillRegistered: true, retryAt: clock.now.addingTimeInterval(3600)))
        #expect(registrar.status.problem(now: clock.now)?.contains("Notifications keep working") == true)

        // The wait is on, so the new topic isn't sent, and isn't covered.
        _ = try await store.addSubscription(topic: "backups", serverID: server.id)
        await registrar.storeDidChange()
        #expect(StubURLProtocol.requests.count == 2, "nothing sent while the relay is at capacity")
        #expect(registrar.status == .atCapacity(stillRegistered: false, retryAt: clock.now.addingTimeInterval(3600)))
    }

    @Test("A launch on a spent day says notifications keep working if the last registration hasn't expired (#37)")
    func overCapacityFromStoredRegistration() async {
        StubURLProtocol.install { _ in Self.overCapacity() }
        let storage = InMemorySettingsStore()
        let clock = Clock()
        storage.setDouble(clock.now.addingTimeInterval(-PushRegistrar.staleAfter * 2).timeIntervalSince1970,
                          forKey: RelayRecords.OldKey.lastRegisteredAt)
        let registrar = clockedRegistrar(clock, storage: storage)
        await registrar.didRegister(deviceToken: Self.token)
        #expect(registrar.status == .atCapacity(stillRegistered: true, retryAt: clock.now.addingTimeInterval(3600)))
        #expect(registrar.isRegistrationStale, "a refused send doesn't count as fresh")
    }

    @Test("Once Retry-After has passed, coming to the front sends again, without a relaunch (#37)")
    func overCapacityRetriesWhenDue() async {
        StubURLProtocol.installSequence([Self.overCapacity(), .status(204)])
        let clock = Clock()
        let registrar = clockedRegistrar(clock)
        await registrar.didRegister(deviceToken: Self.token)

        clock.now = clock.now.addingTimeInterval(3599)
        #expect(await !registrar.retryIfDue())
        #expect(StubURLProtocol.requests.count == 1, "not before the reset")

        clock.now = clock.now.addingTimeInterval(1)
        #expect(await registrar.retryIfDue())
        #expect(StubURLProtocol.requests.count == 2)
        #expect(registrar.status == .registered(topicCount: 1))
        #expect(await !registrar.retryIfDue(), "nothing left to retry")
    }

    @Test("Background refresh sends once the wait is over, even with a fresh registration (#37)")
    func overCapacityRetriesFromBackgroundRefresh() async throws {
        StubURLProtocol.installSequence([.status(204), Self.overCapacity(), .status(204)])
        let clock = Clock()
        let registrar = clockedRegistrar(clock, storage: InMemorySettingsStore())
        await registrar.didRegister(deviceToken: Self.token)
        _ = try await store.addSubscription(topic: "backups", serverID: server.id)
        await registrar.storeDidChange()
        #expect(!registrar.isRegistrationStale)

        clock.now = clock.now.addingTimeInterval(3600)
        await registrar.keepFresh(registerForRemote: {})
        #expect(StubURLProtocol.requests.count == 3)
        #expect(bodies().last?.hashes?.count == 2)
    }

    @Test("Moving to another relay doesn't wait for the old one's capacity (#37)")
    func overCapacityDoesntBlockAnotherRelay() async {
        StubURLProtocol.installSequence([Self.overCapacity(), .status(204), .status(204)])
        var current = Self.relay
        let registrar = registrar(relayURL: { current })
        await registrar.didRegister(deviceToken: Self.token)
        current = URL(string: "https://own-relay.example.org")!
        await registrar.relayURLDidChange()
        #expect(StubURLProtocol.requests.last?.url.host() == "own-relay.example.org")
        #expect(registrar.status == .registered(topicCount: 1))
    }

    @Test("The retry time: Retry-After, capped at a day, or else 00:00 UTC (#37)")
    func capacityRetryDate() {
        let now = TestDate.reference
        #expect(PushRegistrar.capacityRetryDate(retryAfter: 120, now: now) == now.addingTimeInterval(120))
        #expect(PushRegistrar.capacityRetryDate(retryAfter: 10 * 86_400, now: now) == now.addingTimeInterval(86_400))
        let midnight = PushRegistrar.capacityRetryDate(retryAfter: nil, now: now)
        #expect(midnight > now && midnight.timeIntervalSince(now) <= 86_400)
        #expect(Int(midnight.timeIntervalSince1970) % 86_400 == 0)
    }

    @Test("The message names the local reset time, and says when it's tomorrow (#37)")
    func capacityMessageTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Vancouver"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 10)))
        let later = now.addingTimeInterval(3 * 3600)
        let tomorrow = now.addingTimeInterval(20 * 3600)
        let style = Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone)
        let laterTime = later.formatted(style)
        #expect(PushRegistrar.capacityMessage(stillRegistered: true, retryAt: later, now: now, calendar: calendar)
                == "The relay is at capacity today. Notifications keep working, and Pondping will try again after \(laterTime).")
        #expect(PushRegistrar.capacityMessage(stillRegistered: false, retryAt: tomorrow, now: now, calendar: calendar)
            .hasSuffix("Pondping will try again tomorrow after \(tomorrow.formatted(style))."))
    }

    @Test("Other 503s keep the 5xx retries: unavailable, and a proxy's with no JSON (#37)",
          arguments: [
            StubExchange(status: 503, headers: ["Retry-After": "60"],
                         chunks: [Data(#"{"error":"unavailable","message":"x"}"#.utf8)]),
            .status(503, "<html>Service Unavailable</html>"),
          ])
    func otherServiceUnavailableRetried(_ exchange: StubExchange) async {
        StubURLProtocol.installSequence([exchange, exchange, .status(204)])
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 3)
        #expect(registrar.status == .registered(topicCount: 1))
    }

    @Test("PUT and DELETE both read over_capacity and its Retry-After (#37)")
    func clientDecodesOverCapacity() async {
        StubURLProtocol.install { _ in Self.overCapacity(retryAfter: 7200) }
        let client = RelayClient(baseURL: Self.relay, session: StubURLProtocol.makeSession())
        let registration = RelayRegistration(token: "ab", platform: .ios, env: .sandbox, hashes: [])
        await #expect(throws: RelayError.overCapacity(retryAfter: 7200)) { try await client.register(registration) }
        await #expect(throws: RelayError.overCapacity(retryAfter: 7200)) { try await client.unregister(token: "ab") }
        #expect(!RelayError.overCapacity(retryAfter: 7200).isRetryable)
        #expect(PushRegistrar.describe(.overCapacity(retryAfter: 7200)) != "The relay answered 503.")
    }

    @Test("Another 4xx is a bug: not retried, and shown")
    func rejected() async {
        StubURLProtocol.install { _ in .status(400, #"{"error":"invalid_hash","message":"x"}"#) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 1)
        #expect(registrar.status == .failed("The relay refused the registration (400, invalid_hash)."))
    }

    // THREAT-MODEL G5
    @Test("X-18a55dc14a: a relay's error is shown only when it looks like a code (#98)", arguments: [
        "Open evil.example to fix this", "line\\nbreak", "over\\u202ecapacity", "", String(repeating: "a", count: 41),
    ])
    func x_18a55dc14a_freeTextErrorIsNotShown(error: String) async {
        StubURLProtocol.install { _ in .status(400, #"{"error":"\#(error)"}"#) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(registrar.status == .failed("The relay refused the registration (400)."))
    }

    @Test("Moving to another relay registers with the new one, then unregisters from the old (#102)")
    func movesRelay() async {
        StubURLProtocol.install { _ in .status(204) }
        var current = Self.relay
        let registrar = registrar(relayURL: { current })
        await registrar.didRegister(deviceToken: Self.token)

        current = URL(string: "https://own-relay.example.org")!
        await registrar.relayURLDidChange()
        await registrar.waitForUnregisters()

        let requests = StubURLProtocol.requests.map { "\($0.method) \($0.url.host() ?? "")" }
        #expect(requests == [
            "PUT relay.example.com",
            "PUT own-relay.example.org",
            "DELETE relay.example.com",
        ])
    }

    // MARK: Old relays (#85)

    static let newRelay = URL(string: "https://own-relay.example.org")!

    private func log() -> [String] {
        StubURLProtocol.requests.map { "\($0.method) \($0.url.host() ?? "")" }
    }

    /// The relay URL setting, which a test moves, and the registrar it
    /// belongs to, for a `sleep` that moves it mid-retry.
    @MainActor private final class Setting {
        var url = PushRegistrarTests.relay
        weak var registrar: PushRegistrar?
        var moved = false

        /// What Settings does: save the new URL, then tell the registrar.
        func move(to url: URL) async {
            self.url = url
            await registrar?.relayURLDidChange()
            await registrar?.waitForUnregisters()
        }
    }

    private func registrar(_ setting: Setting, storage: InMemorySettingsStore? = nil,
                           sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
                           now: @escaping () -> Date = Date.init) -> PushRegistrar {
        let session = StubURLProtocol.makeSession()
        let registrar = PushRegistrar(
            subscriptions: store,
            relayURL: { setting.url },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: sleep,
            storage: storage,
            now: now
        )
        setting.registrar = registrar
        return registrar
    }

    /// Answers from the old relay with `old` and from the new one with 204.
    private static func answering(old: @escaping @Sendable (RecordedRequest) -> StubExchange) {
        let oldHost = relay.host()
        StubURLProtocol.install { request in
            request.url.host() == oldHost ? old(request) : .status(204)
        }
    }

    @Test("X-068b3e2c25: a failed DELETE to the old relay is kept and sent again on the next launch (#85)")
    func failedUnregisterIsRetried() async {
        let deletes = LockedCounter()
        Self.answering { request in
            request.method == "DELETE" && deletes.next() == 0 ? .status(503, "<html>down</html>") : .status(204)
        }
        let storage = InMemorySettingsStore()
        let setting = Setting()
        let first = registrar(setting, storage: storage)
        await first.didRegister(deviceToken: Self.token)
        await setting.move(to: Self.newRelay)
        #expect(log() == ["PUT relay.example.com", "PUT own-relay.example.org", "DELETE relay.example.com"])
        #expect(RelayRecordsTests.oldRelays(storage) == ["relay.example.com"])

        // A store change inside the retry delay doesn't send it again.
        _ = try? await store.addSubscription(topic: "backups", serverID: server.id)
        await first.storeDidChange()
        #expect(log().filter { $0.hasPrefix("DELETE") }.count == 1)

        // The next launch, with the same saved settings.
        let second = registrar(setting, storage: storage)
        await second.didRegister(deviceToken: Self.token)
        await second.waitForUnregisters()
        #expect(log().suffix(2) == ["PUT own-relay.example.org", "DELETE relay.example.com"])
        #expect(RelayRecordsTests.oldRelays(storage).isEmpty, "forgotten after a 2xx")

        // And the one after sends no DELETE at all.
        let third = registrar(setting, storage: storage)
        await third.didRegister(deviceToken: Self.token)
        await third.waitForUnregisters()
        #expect(log().last == "PUT own-relay.example.org")
        #expect(log().filter { $0.hasPrefix("DELETE") }.count == 2)
    }

    @Test("X-068b3e2c25: a failed DELETE is sent again when the app comes to the front after the delay (#85)")
    func failedUnregisterRetriedWhenDue() async {
        let deletes = LockedCounter()
        Self.answering { request in
            request.method == "DELETE" && deletes.next() == 0 ? StubExchange(failure: .cannotConnectToHost) : .status(204)
        }
        let clock = Clock()
        let setting = Setting()
        let registrar = registrar(setting, now: { clock.now })
        await registrar.didRegister(deviceToken: Self.token)
        await setting.move(to: Self.newRelay)
        #expect(await !registrar.retryIfDue(), "not due yet")
        #expect(log().filter { $0.hasPrefix("DELETE") }.count == 1)

        clock.now = clock.now.addingTimeInterval(PushRegistrar.unregisterRetryDelay + 1)
        #expect(await !registrar.retryIfDue(), "a DELETE doesn't count as registering")
        await registrar.waitForUnregisters()
        #expect(log().last == "DELETE relay.example.com")
        #expect(log().filter { $0.hasPrefix("DELETE") }.count == 2)
    }

    @Test("X-068b3e2c25: moving relay before APNs gives a token still unregisters from the old one once it comes (#85)")
    func unregisterWaitsForToken() async {
        StubURLProtocol.install { _ in .status(204) }
        let storage = InMemorySettingsStore()
        let setting = Setting()
        // Registered with the old relay in an earlier launch.
        await registrar(setting, storage: storage).didRegister(deviceToken: Self.token)
        let registrar = registrar(setting, storage: storage)
        await setting.move(to: Self.newRelay)
        #expect(log() == ["PUT relay.example.com"])

        await registrar.didRegister(deviceToken: Self.token)
        await registrar.waitForUnregisters()
        #expect(log().dropFirst() == ["PUT own-relay.example.org", "DELETE relay.example.com"])
    }

    @Test("X-068b3e2c25: moving back to a relay never sends it a DELETE (#85)")
    func movingBackKeepsRelay() async {
        Self.answering { request in request.method == "DELETE" ? .status(503, "down") : .status(204) }
        let setting = Setting()
        let registrar = registrar(setting, storage: InMemorySettingsStore())
        await registrar.didRegister(deviceToken: Self.token)
        await setting.move(to: Self.newRelay)
        await setting.move(to: Self.relay)
        #expect(log() == [
            "PUT relay.example.com",
            "PUT own-relay.example.org",
            "DELETE relay.example.com",
            "PUT relay.example.com",
            "DELETE own-relay.example.org",
        ])
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.waitForUnregisters()
        #expect(log().last == "PUT relay.example.com")
        #expect(!log().dropFirst(5).contains("DELETE relay.example.com"))
    }

    @Test("X-068b3e2c25: an old relay past its 60-day expiry, or one that calls the DELETE a bug, is dropped (#85)")
    func unregisterGivesUp() async {
        Self.answering { request in request.method == "DELETE" ? .status(400, #"{"error":"invalid_token"}"#) : .status(204) }
        let clock = Clock()
        let storage = InMemorySettingsStore()
        let setting = Setting()
        let first = registrar(setting, storage: storage, now: { clock.now })
        await first.didRegister(deviceToken: Self.token)
        await setting.move(to: Self.newRelay)
        #expect(RelayRecordsTests.oldRelays(storage).isEmpty, "a 400 isn't retried")

        // Queued with no token, then the token comes after the old relay
        // forgot the device on its own.
        StubURLProtocol.install { _ in .status(204) }
        let later = registrar(setting, storage: storage, now: { clock.now })
        await setting.move(to: Self.relay)
        #expect(RelayRecordsTests.oldRelays(storage) == ["own-relay.example.org"], "queued, with no token yet")
        clock.now = clock.now.addingTimeInterval(PushRegistrar.relayExpiry + 1)
        await later.didRegister(deviceToken: Self.token)
        await later.waitForUnregisters()
        #expect(log() == ["PUT relay.example.com"])
        // A day later, in case it was the clock (#125).
        clock.now = clock.now.addingTimeInterval(RelayRecords.expiryConfirmation)
        await later.storeDidChange()
        #expect(log() == ["PUT relay.example.com"])
        #expect(RelayRecordsTests.oldRelays(storage).isEmpty)
    }

    @Test("X-8b8de2daa5: a PUT waiting to retry isn't sent to the old relay after the move (#85)")
    func retryStopsAfterMove() async {
        let puts = LockedCounter()
        Self.answering { request in
            request.method == "PUT" && puts.next() == 0 ? .status(503, "<html>down</html>") : .status(204)
        }
        let setting = Setting()
        // The move happens while the pass sleeps before its retry.
        let registrar = registrar(setting, sleep: { _ in
            await Self.moveOnce(setting)
        })
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.waitForUnregisters()
        #expect(log() == ["PUT relay.example.com", "PUT own-relay.example.org", "DELETE relay.example.com"])
        #expect(registrar.status == .registered(topicCount: 1))
    }

    private static func moveOnce(_ setting: Setting) async {
        guard !setting.moved else { return }
        setting.moved = true
        await setting.move(to: newRelay)
    }

    @Test("X-8b8de2daa5: a PUT the old relay accepts after the move is followed by a DELETE (#85)")
    func acceptedAfterMoveIsUnregistered() async {
        // The stub answers the old relay's PUT, then the setting moves before
        // the registrar reads the answer: the move landed mid-request.
        let moved = LockedCounter()
        let oldHost = Self.relay.host()
        StubURLProtocol.install { request in
            if request.method == "PUT", request.url.host() == oldHost { _ = moved.next() }
            return .status(204)
        }
        let session = StubURLProtocol.makeSession()
        let registrar = PushRegistrar(
            subscriptions: store,
            relayURL: { moved.count > 0 ? Self.newRelay : Self.relay },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            sleep: { _ in }
        )
        await registrar.didRegister(deviceToken: Self.token)
        await registrar.waitForUnregisters()
        #expect(log() == ["PUT relay.example.com", "PUT own-relay.example.org", "DELETE relay.example.com"])
    }

    // THREAT-MODEL I27
    @Test("Relay URLs are checked before they're saved",
          arguments: [
            ("https://relay.example.com/", "https://relay.example.com"),
            ("  HTTPS://relay.example.com  ", "https://relay.example.com"),
            ("http://localhost:8787", "http://localhost:8787"),
            ("ftp://relay.example.com", nil),
            ("relay.example.com", nil),
            ("https://relay.example.com/?x=1", nil),
            ("https://user:pass@relay.example.com", nil),
            ("https://relay.example.com/#frag", nil),
          ] as [(String, String?)])
    func normalizesURL(_ input: String, _ expected: String?) {
        #expect(RelayClient.normalizedURL(input)?.absoluteString == expected)
    }

    // THREAT-MODEL I27
    @Test("The relay's session keeps no cookies, cache or credentials, so nothing ties one registration to the next")
    func relaySessionKeepsNothing() {
        let configuration = RelayClient.session.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
    }

    // THREAT-MODEL I26
    @Test("X-bbb6344baa: a registration names no language; User-Agent is its only identifying header (#73)")
    func x_bbb6344baa_noDeviceLanguage() async throws {
        StubURLProtocol.install { _ in .status(204) }
        await registrar().didRegister(deviceToken: Self.token)

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.headers["Accept-Language"] == "*")
        #expect(request.headers["User-Agent"] == NtfyClient.userAgent)
        let allowed: Set<String> = ["Accept-Language", "Content-Length", "Content-Type", "User-Agent"]
        #expect(Set(request.headers.keys).isSubset(of: allowed), "sent: \(request.headers.keys.sorted())")
    }
}
