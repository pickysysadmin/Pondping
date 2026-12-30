//
//  PushHealthCheckTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The push health check (#13): a configured server, an unconfigured one, and
/// each way the check can fail to reach a verdict.
@Suite("Push health check")
@MainActor
struct PushHealthCheckTests {

    static let topic = "pondping-check-testtopic"
    static let server = PushSample.server()
    static var hash: String { server.ntfyServer!.topicHash(topic) }

    /// What the scripted steps saw.
    final class Log {
        var registered: [String] = []
        var unregistered: [String] = []
        var published: [String] = []
    }

    let storage = InMemorySettingsStore()
    let log = Log()

    /// A check whose relay accepts and whose server takes the publish. With
    /// `delivers`, the push comes back as the router would report it.
    private func check(
        authorized: Bool = true,
        token: Bool = true,
        relayAccepts: Bool = true,
        publishError: (any Error & Sendable)? = nil,
        delivers: Bool = false,
        extensionPreferences: ExtensionPreferences? = nil
    ) -> PushHealthCheck {
        let log = self.log
        let box = WeakBox<PushHealthCheck>()
        let published = PublishLog()
        let steps = PushHealthCheck.Steps(
            isAuthorized: { authorized },
            hasToken: { token },
            register: { hash in
                log.registered.append(hash)
                return relayAccepts
            },
            unregister: { log.unregistered.append($0) },
            relayProblem: { "The relay answered 503." },
            publish: { _, topic in
                if let publishError { throw publishError }
                published.append(topic)
                if delivers {
                    await MainActor.run { _ = box.value?.didReceivePush(hash: Self.hash) }
                }
            }
        )
        let check = PushHealthCheck(
            steps: steps,
            storage: storage,
            extensionPreferences: extensionPreferences,
            timeout: .milliseconds(200),
            now: { TestDate.reference },
            makeTopic: { Self.topic }
        )
        box.value = check
        return check
    }

    @Test("A push that comes back means the server is configured")
    func working() async {
        let check = check(delivers: true)
        let result = await check.run(server: Self.server)
        #expect(result.outcome == .working)
        #expect(log.registered == [Self.hash])
        #expect(check.result(for: Self.server.id)?.outcome == .working)
        #expect(check.runningServerID == nil)
    }

    @Test("A published message with no push back means it isn't configured")
    func notConfigured() async {
        let check = check()
        let result = await check.run(server: Self.server)
        #expect(result.outcome == .notConfigured)
        #expect(check.result(for: Self.server.id)?.outcome == .notConfigured)
    }

    @Test("The check's hash is taken back out of the registration afterwards")
    func unregisters() async throws {
        let check = check()
        await check.run(server: Self.server)
        // The removal isn't awaited by the check.
        for _ in 0..<50 where log.unregistered.isEmpty { await Task.yield() }
        #expect(log.unregistered == [Self.hash])
    }

    @Test("Another push while the check runs isn't taken for the check's")
    func otherPush() async {
        let check = check()
        #expect(!check.didReceivePush(hash: Self.hash), "nothing is pending before a check")
        let running = Task { await check.run(server: Self.server) }
        await Task.yield()
        #expect(!check.didReceivePush(hash: String(repeating: "0", count: 64)))
        #expect(await running.value.outcome == .notConfigured)
    }

    @Test("A push the extension saw while the app was away counts")
    func extensionArrival() async throws {
        let storage = try #require(UserDefaultsSettingsStore(suiteName: "PushHealthCheckTests.\(UUID())"))
        let preferences = ExtensionPreferences(storage: storage)
        let check = check(extensionPreferences: preferences)
        let running = Task { await check.run(server: Self.server) }
        for _ in 0..<50 where preferences.pendingPushCheckHash == nil { await Task.yield() }
        #expect(preferences.pendingPushCheckHash == Self.hash, "the extension can tell the check's push apart")

        preferences.recordPushCheckArrival(Self.hash)
        check.checkExtensionArrival()
        #expect(await running.value.outcome == .working)
        #expect(preferences.pendingPushCheckHash == nil)
    }

    @Test("A server that refuses the write is reported as such, and not kept")
    func publishRefused() async {
        let check = check(publishError: NtfyError.unauthorized(status: 403))
        let result = await check.run(server: Self.server)
        #expect(result.outcome == .publishRefused)
        #expect(check.result(for: Self.server.id) == nil, "a refused publish says nothing about the wiring")
    }

    @Test("Terms not accepted says so, and suggests no ntfy command (#145)")
    func termsNotAccepted() async {
        let check = check(publishError: NtfyError.termsNotAccepted)
        let result = await check.run(server: Self.server)
        #expect(result.outcome == .termsNotAccepted)
        #expect(result.outcome.advice == SyncProblem.termsNotAccepted.detail)
        #expect(check.result(for: Self.server.id) == nil, "it says nothing about instant push")
    }

    @Test("Each missing precondition stops the check before anything is sent",
          arguments: [
            (true, true, true, PushHealthCheck.Outcome.unsupported),
            (false, true, false, PushHealthCheck.Outcome.notificationsOff),
            (true, false, false, PushHealthCheck.Outcome.noToken),
          ])
    func preconditions(authorized: Bool, token: Bool, ntfySH: Bool, expected: PushHealthCheck.Outcome) async {
        let check = check(authorized: authorized, token: token)
        let server = ntfySH ? PushSample.server("https://ntfy.sh", usesRelay: false) : Self.server
        #expect(await check.run(server: server).outcome == expected)
        #expect(log.registered.isEmpty)
    }

    @Test("A relay that won't take the hash fails before the publish")
    func relayFailed() async {
        let check = check(relayAccepts: false)
        let result = await check.run(server: Self.server)
        #expect(result.outcome == .relayFailed)
        #expect(result.detail == "The relay answered 503.")
    }

    // THREAT-MODEL I6b
    @Test("X-910520f363: a server that never answers the publish frees the check for other servers",
          .timeLimit(.minutes(1)))
    func x_910520f363_slowPublishFreesTheSlot() async {
        let slow = PushSample.server("https://slow.example.com", id: UUID())
        let box = WeakBox<PushHealthCheck>()
        let steps = PushHealthCheck.Steps(
            isAuthorized: { true },
            hasToken: { true },
            register: { _ in true },
            unregister: { _ in },
            relayProblem: { nil },
            publish: { server, _ in
                // A trickle: nothing ends it but cancellation.
                if server.id == slow.id { try await Task.sleep(for: .seconds(3600)) }
                await MainActor.run { _ = box.value?.didReceivePush(hash: Self.hash) }
            }
        )
        let check = PushHealthCheck(
            steps: steps,
            storage: storage,
            extensionPreferences: nil,
            timeout: .seconds(5),
            stepDeadline: .milliseconds(300),
            now: { TestDate.reference },
            makeTopic: { Self.topic }
        )
        box.value = check

        let stalled = await check.run(server: slow)

        #expect(stalled.outcome == .publishFailed)
        #expect(check.runningServerID == nil)
        #expect(await check.run(server: Self.server).outcome == .working, "the next server's check isn't refused")
    }

    @Test("Verdicts survive a relaunch, and removed servers are forgotten")
    func persistence() async {
        await check(delivers: true).run(server: Self.server)
        let relaunched = check()
        #expect(relaunched.result(for: Self.server.id)?.outcome == .working)
        relaunched.forgetServers(except: [])
        #expect(check().result(for: Self.server.id) == nil)
    }

    @Test("Throwaway topics are valid ntfy topics with the check's prefix")
    func randomTopic() {
        let topic = PushHealthCheck.randomTopic()
        #expect(topic.hasPrefix("pondping-check-"))
        #expect(topic.count <= 64)
        #expect(topic.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" })
        #expect(topic != PushHealthCheck.randomTopic())
    }

    @Test("Settings' server line shows the last verdict")
    func serverDetail() {
        let section = SidebarModel.ServerSection(id: .init(), host: "ntfy.example.com", lacksInstantPush: false, topics: [])
        let working = PushHealthCheck.Result(outcome: .working, checkedAt: TestDate.reference)
        let missing = PushHealthCheck.Result(outcome: .notConfigured, checkedAt: TestDate.reference)
        #expect(SettingsView.serverDetail(section) == "0 topics · Instant push not checked")
        #expect(SettingsView.serverDetail(section, pushCheck: working) == "0 topics · Instant push working")
        #expect(SettingsView.serverDetail(section, pushCheck: missing) == "0 topics · Instant push not configured")
    }

    @Test("The server.yml lines use the address as added and the relay without a slash")
    func snippet() {
        let snippet = PushSetupView.snippet(
            baseURL: "https://ntfy.example.com",
            relayURL: URL(string: "https://pondping-relay.pickysysadmin.ca/")!
        )
        #expect(snippet == """
        base-url: "https://ntfy.example.com"
        upstream-base-url: "https://pondping-relay.pickysysadmin.ca"
        """)
    }
}

/// The topics the stub server was asked to publish to, from a `@Sendable`
/// closure.
nonisolated final class PublishLog: @unchecked Sendable {
    private let lock = NSLock()
    private var topics: [String] = []
    func append(_ topic: String) { lock.withLock { topics.append(topic) } }
}
