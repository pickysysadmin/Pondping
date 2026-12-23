//
//  PushHandlerTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// What the Notification Service Extension does with a push (#12), against an
/// in-memory store and a scripted server.
@Suite("Push handler")
struct PushHandlerTests {

    let store: SwiftDataStore
    let credentials = EphemeralCredentialStore()
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot

    init() async throws {
        store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .token, usesRelay: true)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        try credentials.save(.token("tk_secret"), for: try NtfyServerURL("https://ntfy.example.com"))
    }

    private var payload: [AnyHashable: Any] { PushSample.userInfo(hash: RelayTargetsTests.alertsHash) }

    private func handler(_ fetch: @escaping PushHandler.FetchMessage) -> PushHandler {
        PushHandler(subscriptions: store, messages: store, credentials: credentials, fetchMessage: fetch, removeFiles: { _ in }, quietenGeneric: {}, emojiTable: [:])
    }

    // THREAT-MODEL I8, I24
    @Test("A push fetches the message by its poll ID, stores it, and rewrites the notification")
    func rewrites() async throws {
        let seen = Recorder()
        let outcome = await handler { server, login, id, topic in
            seen.record("\(server) \(topic) \(id) \(login?.authorizationHeader ?? "-")")
            return NtfyMessage(id: id, time: TestDate.reference, topic: topic, title: "Disk full", message: "98%")
        }.handle(userInfo: payload)

        #expect(seen.values == ["https://ntfy.example.com alerts abcDEF123456 Bearer tk_secret"])
        guard case .rewritten(let content, let message, let server) = outcome else {
            Issue.record("Expected a rewrite, got \(outcome)")
            return
        }
        #expect(content.title == "Disk full")
        #expect(content.body == "98%")
        #expect(content.badge == 1)
        #expect(server.id == self.server.id)
        #expect(message.id == MessageID(subscriptionID: subscription.id, ntfyID: "abcDEF123456"))
        #expect(try await store.message(id: message.id) != nil)
    }

    @Test("The single-message fetch doesn't move the since= marker")
    func keepsSyncMarker() async throws {
        _ = await handler { _, _, id, topic in
            NtfyMessage(id: id, time: TestDate.reference, topic: topic, message: "hi")
        }.handle(userInfo: payload)
        #expect(try await store.lastMessageID(for: subscription.id) == nil)
    }

    @Test("A message the app already stored keeps its read state, and the badge doesn't count it")
    func alreadyRead() async throws {
        let message = NtfyMessage(id: "abcDEF123456", time: TestDate.reference, topic: "alerts", message: "hi")
        try await store.upsert([message], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: subscription.id, ntfyID: message.id), true)

        let outcome = await handler { _, _, _, _ in message }.handle(userInfo: payload)
        guard case .rewritten(let content, let stored, _) = outcome else {
            Issue.record("Expected a rewrite, got \(outcome)")
            return
        }
        #expect(stored.isRead)
        #expect(content.badge == 0)
    }

    @Test("The push check's own push is recognised and nothing is fetched (#13)")
    func pushCheck() async {
        let checkHash = String(repeating: "c", count: 64)
        var handler = handler { _, _, _, _ in
            Issue.record("the check's push isn't fetched")
            return nil
        }
        handler.pushCheckHash = checkHash
        #expect(await handler.handle(userInfo: PushSample.userInfo(hash: checkHash)) == .pushCheck(hash: checkHash))
    }

    @Test("A server that fails leaves the generic text")
    func fetchFails() async {
        let outcome = await handler { _, _, _, _ in throw URLError(.timedOut) }.handle(userInfo: payload)
        #expect(outcome == .generic(.fetchFailed))
    }

    @Test("A message the server no longer has leaves the generic text")
    func messageGone() async {
        let outcome = await handler { _, _, _, _ in nil }.handle(userInfo: payload)
        #expect(outcome == .generic(.messageGone))
    }

    // THREAT-MODEL I9
    @Test("A fetched event that isn't a message, under the requested ID, is neither stored nor shown")
    func onlyMessageEvents() async throws {
        let outcome = await handler { _, _, id, topic in
            ntfyEvent(id, topic: topic, event: "message_delete", sequenceID: "s1")
        }.handle(userInfo: payload)

        #expect(outcome == .generic(.messageGone))
        #expect(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "abcDEF123456")) == nil)
    }

    // THREAT-MODEL I8
    @Test("A hash with no subscription, like the relay's test push, isn't fetched")
    func noMatch() async {
        let fetched = Recorder()
        let outcome = await handler { _, _, _, _ in
            fetched.record("fetched")
            return nil
        }.handle(userInfo: PushSample.userInfo(hash: String(repeating: "0", count: 64), pollID: "testpush0000"))
        #expect(outcome == .generic(.noMatchingSubscription))
        #expect(fetched.values.isEmpty)
    }

    // THREAT-MODEL I7
    @Test("A payload that isn't the relay's is left alone")
    func notRelay() async {
        let outcome = await handler { _, _, _, _ in nil }.handle(userInfo: ["aps": ["alert": "hi"]])
        #expect(outcome == .generic(.notARelayPayload))
    }
}

/// Collects strings from a `@Sendable` closure.
nonisolated final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func record(_ value: String) { lock.withLock { stored.append(value) } }
    var values: [String] { lock.withLock { stored } }
}
