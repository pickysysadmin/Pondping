//
//  RelayRecordsTests.swift
//  PondpingTests
//

import Foundation
import Synchronization
import Testing
@testable import Pondping

/// One saved record of what each relay may hold (#125). Named after the
/// audit's finding ids. `PushRegistrarTests` and `SlowRelayTests` have the
/// moves and retries from #85 and #102.
@Suite("Relay records", .serialized)
@MainActor
struct RelayRecordsTests {

    nonisolated static let a = URL(string: "https://a.example.com")!
    nonisolated static let b = URL(string: "https://b.example.com")!
    nonisolated static let c = URL(string: "https://c.example.com")!
    nonisolated static let token = Data(repeating: 0x01, count: 32)
    nonisolated static let newToken = Data(repeating: 0x02, count: 32)
    nonisolated static let hash = String(repeating: "d", count: 64)

    let store: SwiftDataStore
    let server: ServerSnapshot
    let device = Device()

    init() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.install { _ in .status(204) }
        store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        _ = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    /// What outlives the app's process, and the process in front of it.
    @MainActor final class Device {
        let storage = InMemorySettingsStore()
        var url = RelayRecordsTests.a
        var now = TestDate.reference
        var push: PushRegistrar!

        /// What Settings does.
        func move(to url: URL) async {
            self.url = url
            await push.relayURLDidChange()
        }

        /// iOS starting the app for a background refresh. True if it asked APNs
        /// for a token, which then comes.
        func backgroundRefresh() async -> Bool {
            var asked = false
            await push.keepFresh(registerForRemote: {
                asked = true
                Task { await self.push.didRegister(deviceToken: RelayRecordsTests.token) }
            })
            return asked
        }
    }

    /// Starts the app's process, or ends it and starts another.
    private func launch(sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) {
        let session = StubURLProtocol.makeSession()
        let device = device
        device.push = PushRegistrar(
            subscriptions: store,
            relayURL: { device.url },
            makeClient: { RelayClient(baseURL: $0, session: session) },
            // The wait for a token has to be a real one, or it's over first.
            sleep: { $0 == .seconds(10) ? try await Task.sleep(for: .seconds(2)) : try await sleep($0) },
            storage: device.storage,
            now: { device.now }
        )
    }

    private func register(_ token: Data = Self.token) async {
        await device.push.didRegister(deviceToken: token)
        await device.push.waitForUnregisters()
    }

    private func removeTopics() async throws {
        for topic in try await store.subscriptions() { try await store.deleteSubscription(id: topic.id) }
    }

    nonisolated static func saved(_ storage: InMemorySettingsStore) -> [RelayRecord] {
        storage.string(forKey: RelayRecords.key)
            .flatMap { try? JSONDecoder().decode([RelayRecord].self, from: Data($0.utf8)) } ?? []
    }

    /// The hosts that still have a `DELETE` coming.
    nonisolated static func oldRelays(_ storage: InMemorySettingsStore) -> [String] {
        saved(storage).filter { $0.leftAt != nil }.map { $0.url.host() ?? "" }
    }

    nonisolated private struct Body: Decodable {
        let token: String
        let hashes: [String]?
    }

    nonisolated private static func body(_ request: RecordedRequest) -> Body? {
        request.body.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
    }

    /// `PUT a`, `DELETE b`.
    private func log() -> [String] {
        StubURLProtocol.requests.map { "\($0.method) \($0.url.host()?.prefix(1) ?? "")" }
    }

    // MARK: X-cc14b005d3: a failed send outlives the process

    // THREAT-MODEL I26b
    @Test("X-cc14b005d3: a topic's removal that failed is sent by a background launch (#125)")
    func x_cc14b005d3_failedRemovalIsSentInBackground() async throws {
        launch()
        await register()
        try await removeTopics()
        StubURLProtocol.install { _ in .status(503) }
        await device.push.storeDidChange()

        launch()
        StubURLProtocol.install { _ in .status(204) }
        #expect(!device.push.isRegistrationStale, "the last success is recent")
        #expect(await device.backgroundRefresh())
        #expect(StubURLProtocol.requests.compactMap(Self.body).map(\.hashes) == [[]])

        launch()
        #expect(await !device.backgroundRefresh(), "nothing is owed any more")
        #expect(StubURLProtocol.requests.count == 1)
    }

    // THREAT-MODEL I26b
    @Test("X-cc14b005d3: a removal refused at capacity is sent by a background launch once the wait is over (#125)")
    func x_cc14b005d3_capacityOutlivesProcess() async throws {
        launch()
        await register()
        try await removeTopics()
        StubURLProtocol.install { _ in PushRegistrarTests.overCapacity(retryAfter: 3600) }
        await device.push.storeDidChange()

        launch()
        StubURLProtocol.install { _ in .status(204) }
        #expect(await !device.backgroundRefresh(), "the relay asked for an hour")
        #expect(StubURLProtocol.requests.isEmpty)
        device.now += 3600
        #expect(await device.backgroundRefresh())
        #expect(StubURLProtocol.requests.compactMap(Self.body).map(\.hashes) == [[]])
    }

    // THREAT-MODEL I26b
    @Test("X-cc14b005d3: after a move whose first PUT failed, a background launch sends it, and the old relay's DELETE (#125)")
    func x_cc14b005d3_failedMoveIsFinishedInBackground() async {
        launch()
        await register()
        StubURLProtocol.install { _ in .status(503) }
        await device.move(to: Self.b)
        await device.push.waitForUnregisters()

        launch()
        StubURLProtocol.install { _ in .status(204) }
        #expect(await device.backgroundRefresh())
        #expect(log() == ["PUT b", "DELETE a"])
        #expect(Self.oldRelays(device.storage).isEmpty)
    }

    // THREAT-MODEL I26b
    @Test("X-cc14b005d3: a removal the process ended before sending is noticed by a background launch (#125)")
    func x_cc14b005d3_unsentRemovalIsNoticed() async throws {
        launch()
        await register()
        try await removeTopics()

        launch()
        #expect(await device.backgroundRefresh())
        #expect(StubURLProtocol.requests.compactMap(Self.body).map(\.hashes).last == [])
    }

    @Test("A store that won't open doesn't make a background launch take every topic off the relay (#125)")
    func fallbackStoreSendsNothing() async throws {
        launch()
        await register()
        let file = FileManager.default.temporaryDirectory.appending(path: "RelayRecordsTests-\(UUID().uuidString)")
        try Data("not a folder".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        var asked = false
        let environment = AppEnvironment(
            location: .file(file.appending(path: "store.sqlite")),
            defaultsSuite: "ca.pickysysadmin.Pondping.relayRecordsTests",
            makePush: { fallback in
                let session = StubURLProtocol.makeSession()
                return PushRegistrar(
                    subscriptions: fallback, relayURL: { Self.a }, makeClient: { RelayClient(baseURL: $0, session: session) },
                    // Only called to wait for a token.
                    sleep: { _ in await MainActor.run { asked = true } }, storage: device.storage, now: { TestDate.reference })
            })
        #expect(environment.startupFailure != nil)
        await environment.backgroundRefresh.run()
        #expect(!asked)
        #expect(StubURLProtocol.requests.count == 1)
    }

    @Test("A background launch sends an old relay's DELETE without waiting for a token (#125)")
    func oldRelayNeedsNoToken() async {
        launch()
        await register()
        StubURLProtocol.install { $0.method == "DELETE" ? .status(503) : .status(204) }
        await device.move(to: Self.b)
        await device.push.waitForUnregisters()

        launch()
        StubURLProtocol.install { _ in .status(204) }
        #expect(await !device.backgroundRefresh())
        #expect(log().isEmpty, "not within the wait after the failure")
        device.now += PushRegistrar.unregisterRetryDelay
        #expect(await !device.backgroundRefresh())
        #expect(log() == ["DELETE a"])
    }

    @Test("A registration the relay calls a bug isn't owed, in this process or the next (#102, #125)")
    func refusalIsNotOwed() async throws {
        launch()
        await register()
        // One without an answer, then a refusal: which topics it holds isn't known.
        try await removeTopics()
        StubURLProtocol.installSequence([.status(503), .status(400)])
        await device.push.storeDidChange()
        #expect(await !device.push.retryIfDue())
        let record = try #require(Self.saved(device.storage).first)
        #expect(!record.isSendOwed)
        #expect(record.accepted?.hashes == nil)
    }

    // MARK: F-6cbc21f5a6: moving back

    // THREAT-MODEL I26a
    @Test("F-6cbc21f5a6: A to B, back to A, then C, before a token came: A still gets its DELETE (#125)")
    func f_6cbc21f5a6_movesBeforeToken() async throws {
        launch()
        await register()
        launch()
        StubURLProtocol.install { _ in .status(204) }
        for url in [Self.b, Self.a, Self.c] { await device.move(to: url) }
        #expect(log().isEmpty)
        #expect(Self.oldRelays(device.storage) == ["a.example.com"])

        await register()
        #expect(log() == ["PUT c", "DELETE a"])
        #expect(Self.oldRelays(device.storage).isEmpty)
    }

    // THREAT-MODEL I26a
    @Test("F-6cbc21f5a6: the same moves while B is slow to answer: A and B both get a DELETE (#125)")
    func f_6cbc21f5a6_movesDuringSlowPut() async throws {
        launch()
        await register()
        let device = device
        StubURLProtocol.install { request in
            if request.method == "PUT", request.url.host() == Self.b.host() {
                Task { @MainActor in
                    await device.move(to: Self.a)
                    await device.move(to: Self.c)
                }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return .status(204)
        }
        await device.move(to: Self.b)
        await device.push.waitForUnregisters()
        #expect(log().prefix(2) == ["PUT b", "PUT c"])
        #expect(Set(log().dropFirst(2)) == ["DELETE a", "DELETE b"])
        #expect(Self.oldRelays(device.storage).isEmpty)
    }

    @Test("Away and back while a PUT was in flight, then refused at capacity: it's still sent once the wait is over (#125)")
    func moveBackStillOwesSend() async {
        launch()
        await register()
        let device = device
        let once = LockedCounter()
        StubURLProtocol.install { _ in
            guard once.next() == 0 else { return .status(204) }
            Task { @MainActor in
                await device.move(to: Self.b)
                await device.move(to: Self.a)
            }
            Thread.sleep(forTimeInterval: 0.3)
            return PushRegistrarTests.overCapacity(retryAfter: 3600)
        }
        await device.push.sync(force: true)
        #expect(log() == ["PUT a"])
        device.now += 3600
        #expect(await device.push.retryIfDue())
        #expect(log() == ["PUT a", "PUT a"])
    }

    // MARK: F-f564a2a9a6: the old relay's Retry-After

    // THREAT-MODEL I6b
    @Test("F-f564a2a9a6: a relay left while its PUT was in flight can't make the new one wait (#125)", .timeLimit(.minutes(1)))
    func f_f564a2a9a6_noWaitForRelayLeft() async {
        let wait = SlowRelayTests.RetryWait()
        launch(sleep: { try await wait($0) })
        let device = device
        StubURLProtocol.install { request in
            guard request.url.host() == Self.a.host() else { return .status(204) }
            if request.method == "PUT" {
                Task { @MainActor in await device.move(to: Self.b) }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return StubExchange(status: 429, headers: ["Retry-After": "300"])
        }
        await register()
        #expect(wait.started.count == 0, "it waited for the relay the reader had left")
        #expect(log() == ["PUT a", "PUT b", "DELETE a"])
    }

    // MARK: Every order

    /// The relays, for a test that needs to know what each one holds.
    nonisolated final class Relays: Sendable {
        enum Answer: CaseIterable { case ok, down, lost, overCapacity }
        struct State {
            var answer = Answer.ok
            var held: [String: Set<String>] = [:]
            var unrecorded: [String] = []
        }
        let state = Mutex(State())

        /// Applies a request, and notes a token held by a relay that has no
        /// saved record of it, at the moment the relay gets it: from here on
        /// the process may end.
        func handle(_ request: RecordedRequest, storage: InMemorySettingsStore) -> StubExchange {
            let host = request.url.host() ?? ""
            let body = RelayRecordsTests.body(request)
            return state.withLock { state in
                if state.answer == .down { return .status(503) }
                if state.answer == .overCapacity { return PushRegistrarTests.overCapacity(retryAfter: 60) }
                if let body {
                    if request.method == "DELETE" {
                        state.held[host]?.remove(body.token)
                    } else if state.answer == .lost {
                        state.held[host, default: []].insert(body.token)
                    } else {
                        // An accepted token replaces the ones before it, which
                        // died when APNs gave it out.
                        state.held[host] = [body.token]
                    }
                }
                Self.check(&state, storage)
                return state.answer == .lost ? StubExchange(failure: .networkConnectionLost) : .status(204)
            }
        }

        static func check(_ state: inout State, _ storage: InMemorySettingsStore) {
            let saved = Dictionary(RelayRecordsTests.saved(storage).map { ($0.url.host() ?? "", Set($0.tokens)) }) { $0.union($1) }
            for (host, tokens) in state.held where !tokens.isSubset(of: saved[host] ?? []) {
                state.unrecorded.append(host)
            }
        }
    }

    /// Moves, new tokens, relaunches, topic changes and failures in 60 random
    /// orders, a move sometimes landing during a request. Seeded, so a failure
    /// repeats.
    // THREAT-MODEL I26a
    @Test("Whatever the order, a relay that may hold a token has a record, and in the end only the relay in use holds one (#125)",
          .timeLimit(.minutes(2)))
    func everyOrder() async throws {
        for seed in 1...60 as ClosedRange<UInt64> {
            var random = SplitMix(state: seed)
            let device = device
            let relays = Relays()
            StubURLProtocol.reset()
            device.storage.setString(nil, forKey: RelayRecords.key)
            StubURLProtocol.install { relays.handle($0, storage: device.storage) }
            launch()
            var hasToken = false
            var current = Self.token
            var steps: [String] = []
            for _ in 0..<14 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0...3:
                    let urls = (0..<Int.random(in: 1...3, using: &random)).map { _ in [Self.a, Self.b, Self.c].randomElement(using: &random)! }
                    steps.append("move \(urls.map { $0.host()!.prefix(1) }.joined())")
                    // All at once, so that some land during another's request.
                    let moves = urls.map { url in Task { await device.move(to: url) } }
                    for move in moves { await move.value }
                case 4...5:
                    if Bool.random(using: &random) { current = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &random) }) }
                    steps.append("token")
                    hasToken = true
                    await device.push.didRegister(deviceToken: current)
                case 6:
                    steps.append("relaunch")
                    await device.push.waitForUnregisters()
                    launch()
                    hasToken = false
                case 7...8:
                    let answer = Relays.Answer.allCases.randomElement(using: &random)!
                    steps.append("\(answer)")
                    relays.state.withLock { $0.answer = answer }
                default:
                    steps.append("later")
                    device.now += 3600
                    await device.push.retryIfDue()
                }
                await device.push.waitForUnregisters()
                let unrecorded = relays.state.withLock { state in
                    Relays.check(&state, device.storage)
                    return state.unrecorded
                }
                try #require(unrecorded.isEmpty, "seed \(seed): \(steps)")
            }

            // Every relay answers again.
            relays.state.withLock { $0.answer = .ok }
            device.now += PushRegistrar.maxCapacityWait
            if hasToken { await device.push.sync(force: true) } else { await register(current) }
            await device.push.retryIfDue()
            await device.push.waitForUnregisters()
            let held = relays.state.withLock { $0.held.filter { !$0.value.isEmpty } }
            try #require(held == [device.url.host()!: [current.hexString]], "seed \(seed): \(steps)")
            #expect(Self.saved(device.storage).map(\.url) == [device.url])
        }
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // THREAT-MODEL I26a
    @Test("A new token while A, B, A and C go by: each relay is told to forget the one it was sent (#125)")
    func tokenChangesMidMove() async throws {
        launch()
        await register()
        StubURLProtocol.install { $0.method == "DELETE" ? .status(503) : .status(204) }
        await device.move(to: Self.b)
        await device.push.waitForUnregisters()
        // A new token at the next launch. B gets it, A only ever had the first.
        launch()
        await register(Self.newToken)
        launch()
        for url in [Self.a, Self.c] { await device.move(to: url) }

        StubURLProtocol.install { _ in .status(204) }
        await register(Self.newToken)
        let deletes = StubURLProtocol.requests.filter { $0.method == "DELETE" }
            .map { "\($0.url.host()!.prefix(1)) \(Self.body($0)!.token.prefix(2))" }
        #expect(Set(deletes) == ["a 01", "b 02"])
        #expect(deletes.count == 2)
    }

    @Test("Moving back while the DELETE is in flight keeps the token its PUT sends next (#125)", .timeLimit(.minutes(1)))
    func moveBackDuringDelete() async {
        launch()
        await register()
        let device = device
        let once = LockedCounter()
        StubURLProtocol.install { request in
            if request.method == "DELETE", once.next() == 0 {
                Task { @MainActor in await device.move(to: Self.a) }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return .status(204)
        }
        await device.move(to: Self.b)
        #expect(await eventually { log() == ["PUT b", "DELETE a", "PUT a", "DELETE b"] })
        await device.push.waitForUnregisters()
        #expect(Self.saved(device.storage).map(\.url) == [Self.a])
        #expect(Self.saved(device.storage).first?.tokens == [Self.token.hexString])
    }

    @Test("Another spelling of the same relay isn't a move, so the relay in use gets no DELETE (#125)",
          arguments: ["https://a.example.com:443", "https://A.example.com", "https://a.example.com."])
    func sameRelayRespelled(_ address: String) async throws {
        launch()
        await register()
        await device.move(to: try #require(URL(string: address)))
        await device.push.waitForUnregisters()
        #expect(StubURLProtocol.requests.map(\.method) == ["PUT", "PUT"])
        #expect(Self.saved(device.storage).count == 1)
    }

    @Test("Another path, port or scheme is another relay (#125)",
          arguments: ["https://a.example.com/x", "https://a.example.com:8443", "http://a.example.com"])
    func otherRelayOnSameHost(_ address: String) throws {
        #expect(try !#require(URL(string: address)).isSameRelay(as: Self.a))
    }

    // MARK: Updating from before #125

    private static let oldToken = String(repeating: "0e", count: 32)

    /// As the last build saved it: in use, a relay whose `DELETE` failed, and
    /// one that got two tokens.
    private func saveOldFormat(sentTo url: String = "https://a.example.com") {
        let since = TestDate.reference.addingTimeInterval(-86_400).timeIntervalSinceReferenceDate
        device.storage.setString(
            #"{"url":"\#(url)","tokens":["\#(Self.token.hexString)"]}"#, forKey: "ca.pickysysadmin.Pondping.push.sentTokens")
        device.storage.setString(
            #"[{"url":"https://b.example.com","token":"\#(Self.oldToken)","since":\#(since)},"#
                + #"{"url":"https://c.example.com","token":"\#(Self.oldToken)","since":\#(since)},"#
                + #"{"url":"https://c.example.com","token":"\#(Self.token.hexString)","since":\#(since)}]"#,
            forKey: "ca.pickysysadmin.Pondping.push.pendingUnregisters")
        device.storage.setDouble(TestDate.reference.timeIntervalSince1970, forKey: "ca.pickysysadmin.Pondping.push.lastRegisteredAt")
    }

    // THREAT-MODEL I26a
    @Test("After the update, relays saved in the old format still get their DELETEs, with their own tokens (#125)")
    func oldFormatIsCarriedOver() async throws {
        saveOldFormat()
        launch()
        let records = Self.saved(device.storage)
        #expect(Set(records.map(\.url)) == [Self.a, Self.b, Self.c])
        #expect(records.first { $0.url == Self.a }?.leftAt == nil)
        #expect(records.first { $0.url == Self.c }?.tokens == [Self.oldToken, Self.token.hexString])
        #expect(records.first { $0.url == Self.b }?.leftAt == TestDate.reference.addingTimeInterval(-86_400))
        for key in ["sentTokens", "pendingUnregisters"] {
            #expect(device.storage.string(forKey: "ca.pickysysadmin.Pondping.push.\(key)") == nil)
        }
        #expect(device.storage.double(forKey: "ca.pickysysadmin.Pondping.push.lastRegisteredAt") == nil)

        // A second launch before anything was sent.
        launch()
        await register()
        #expect(log() == ["PUT a", "DELETE b", "DELETE c", "DELETE c"])
        let tokens = StubURLProtocol.requests.compactMap(Self.body).map(\.token)
        #expect(tokens == [Self.token.hexString, Self.oldToken, Self.oldToken, Self.token.hexString])
        #expect(Self.saved(device.storage).map(\.url) == [Self.a])
    }

    @Test("After the update, a background launch sends once, in case the last build had something unsent (#125)")
    func oldFormatIsSentInBackground() async {
        saveOldFormat()
        launch()
        #expect(!device.push.isRegistrationStale)
        #expect(await device.backgroundRefresh())
        #expect(log().first == "PUT a")
        launch()
        #expect(await !device.backgroundRefresh())
    }

    // THREAT-MODEL I26a
    @Test("The last build ended between saving a new relay and queuing the old one (#125)")
    func oldFormatMidMove() async {
        saveOldFormat(sentTo: "https://a.example.com")
        device.url = URL(string: "https://d.example.com")!
        launch()
        #expect(Set(Self.oldRelays(device.storage)) == ["a.example.com", "b.example.com", "c.example.com"])
        #expect(device.push.isRegistrationStale, "the saved time was another relay's")
    }

    // MARK: Damaged records

    @Test("A saved value that can't be read counts as never registered, and is replaced (#125)",
          arguments: ["", "{", "[]", "{\"url\":1}", "[{\"url\":\"https://a.example.com\"}]", "[1,null,\"x\"]"])
    func unreadableRecords(_ text: String) async {
        device.storage.setString(text, forKey: RelayRecords.key)
        launch()
        #expect(device.push.isRegistrationStale)
        #expect(await device.backgroundRefresh())
        #expect(log() == ["PUT a"])
        #expect(Self.saved(device.storage).first?.isSettled == true)
    }

    // THREAT-MODEL I26a
    @Test("One damaged record doesn't take the others with it (#125)")
    func oneDamagedRecord() async {
        launch()
        await register()
        StubURLProtocol.install { $0.method == "DELETE" ? .status(503) : .status(204) }
        await device.move(to: Self.b)
        await device.push.waitForUnregisters()
        let text = device.storage.string(forKey: RelayRecords.key) ?? ""
        device.storage.setString(#"[{"url":"https://c.example.com","tokens":7},"# + text.dropFirst(), forKey: RelayRecords.key)

        launch()
        StubURLProtocol.install { _ in .status(204) }
        await register()
        #expect(log() == ["PUT b", "DELETE a"])
    }

    // THREAT-MODEL I27
    @Test("A saved address that couldn't be a relay's gets no request (#125)")
    func savedAddressIsChecked() async {
        device.storage.setString(
            #"[{"url":"https://u:p@b.example.com","tokens":["01"],"isSendOwed":false,"leftAt":\#(TestDate.reference.timeIntervalSinceReferenceDate)}]"#,
            forKey: RelayRecords.key)
        launch()
        await register()
        #expect(log() == ["PUT a"])
    }

    // MARK: Limits and the clock

    private func records(current: URL, now: Date) -> RelayRecords {
        RelayRecords(storage: device.storage, current: current, now: now)
    }

    @Test("At most 8 old relays, the oldest going first, and 4 tokens each (#125)")
    func limits() {
        let records = records(current: Self.a, now: device.now)
        for index in 0..<12 {
            let url = URL(string: "https://r\(index).example.com")!
            records.settle(current: url, now: device.now)
            for token in 0..<6 { records.willRegister("0\(token)", with: url) }
        }
        #expect(Self.oldRelays(device.storage) == (3...10).map { "r\($0).example.com" })
        #expect(records.all.allSatisfy { $0.tokens == ["02", "03", "04", "05"] })

        // An old relay's record keeps no topics.
        records.didRegister("05", hashes: [Self.hash], with: URL(string: "https://r11.example.com")!, now: device.now)
        #expect(device.storage.string(forKey: RelayRecords.key)?.contains(Self.hash) == true)
        records.settle(current: Self.a, now: device.now)
        #expect(device.storage.string(forKey: RelayRecords.key)?.contains(Self.hash) == false)
    }

    @Test("A clock set 70 days ahead for a moment loses no old relay; 60 real days do (#125)")
    func clockAheadForAMoment() {
        let start = device.now
        let records = records(current: Self.a, now: start)
        records.willRegister("01", with: Self.a)
        records.settle(current: Self.b, now: start)
        records.settle(current: Self.b, now: start + 70 * 86_400)
        #expect(records[Self.a]?.isExpired(at: start + 70 * 86_400) == true, "nothing is sent to it")
        records.settle(current: Self.b, now: start + 60)
        #expect(records[Self.a]?.expiredSeenAt == nil)

        records.settle(current: Self.b, now: start + 61 * 86_400)
        #expect(records[Self.a] != nil)
        records.settle(current: Self.b, now: start + 62 * 86_400)
        #expect(records[Self.a] == nil)
    }

    @Test("Times saved while the clock was ahead don't outlast it (#125)")
    func clockMovedBack() throws {
        let ahead = device.now + 400 * 86_400
        let records = records(current: Self.a, now: ahead)
        records.willRegister("01", with: Self.a)
        records.didRegister("01", hashes: [], with: Self.a, now: ahead)
        #expect(try #require(records[Self.a]).isStale(at: device.now), "or it isn't refreshed until the clock gets there")
        records.wait(for: Self.a, until: ahead + 3600)
        #expect(try #require(records[Self.a]).isWaiting(at: ahead))
        #expect(try !#require(records[Self.a]).isWaiting(at: device.now))

        records.settle(current: Self.b, now: ahead)
        records.settle(current: Self.b, now: device.now)
        #expect(records[Self.a]?.leftAt == device.now)
    }

    @Test("At capacity, a relay that never accepted a registration isn't said to keep working (#37, #125)")
    func capacityIsPerRelay() async {
        launch()
        await register()
        StubURLProtocol.install { _ in PushRegistrarTests.overCapacity() }
        await device.move(to: Self.b)
        #expect(device.push.status == .atCapacity(stillRegistered: false, retryAt: device.now + 3600))

        // And one that did still is, after a relaunch, but not for a new topic.
        await device.push.waitForUnregisters()
        await device.move(to: Self.c)
        StubURLProtocol.install { _ in .status(204) }
        await device.push.sync(force: true)
        device.now += 3600
        await device.push.retryIfDue()
        launch()
        StubURLProtocol.install { _ in PushRegistrarTests.overCapacity() }
        await register()
        #expect(device.push.status == .atCapacity(stillRegistered: true, retryAt: device.now + 3600))
        _ = try? await store.addSubscription(topic: "backups", serverID: server.id)
        await device.push.storeDidChange()
        #expect(device.push.status == .atCapacity(stillRegistered: false, retryAt: device.now + 3600))
    }
}
