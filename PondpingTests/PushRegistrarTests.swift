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
        store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory))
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

    @Test("Another 4xx is a bug: not retried, and shown")
    func rejected() async {
        StubURLProtocol.install { _ in .status(400, #"{"error":"invalid_hash","message":"x"}"#) }
        let registrar = registrar()
        await registrar.didRegister(deviceToken: Self.token)
        #expect(StubURLProtocol.requests.count == 1)
        #expect(registrar.status == .failed("The relay refused the registration (400, invalid_hash)."))
    }

    @Test("Moving to another relay unregisters from the old one, then registers with the new")
    func movesRelay() async {
        StubURLProtocol.install { _ in .status(204) }
        var current = Self.relay
        let registrar = registrar(relayURL: { current })
        await registrar.didRegister(deviceToken: Self.token)

        current = URL(string: "https://own-relay.example.org")!
        await registrar.relayURLDidChange(from: Self.relay)

        let requests = StubURLProtocol.requests.map { "\($0.method) \($0.url.host() ?? "")" }
        #expect(requests == [
            "PUT relay.example.com",
            "DELETE relay.example.com",
            "PUT own-relay.example.org",
        ])
    }

    @Test("Relay URLs are checked before they're saved",
          arguments: [
            ("https://relay.example.com/", "https://relay.example.com"),
            ("  HTTPS://relay.example.com  ", "https://relay.example.com"),
            ("http://localhost:8787", "http://localhost:8787"),
            ("ftp://relay.example.com", nil),
            ("relay.example.com", nil),
            ("https://relay.example.com/?x=1", nil),
          ] as [(String, String?)])
    func normalizesURL(_ input: String, _ expected: String?) {
        #expect(RelayClient.normalizedURL(input)?.absoluteString == expected)
    }
}
