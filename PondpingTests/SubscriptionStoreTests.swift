//
//  SubscriptionStoreTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

@Suite("Subscription store")
struct SubscriptionStoreTests {

    @Test("Adding a server twice returns the same row")
    func addServerDedupes() async throws {
        let store = try makeTestStore()

        let first = try await store.addServer(try NtfyServerURL("ntfy.example.com"), authKind: .token, usesRelay: true)
        let second = try await store.addServer(try NtfyServerURL("https://NTFY.example.com/"), authKind: .none, usesRelay: false)

        #expect(first.id == second.id)
        #expect(second.authKind == .token)
        #expect(try await store.servers().count == 1)
    }

    @Test("A server's reported base URL feeds the topic hash, unless it names another origin")
    func reportedBaseURL() async throws {
        let store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com:443"), authKind: .none, usesRelay: true)

        try await store.setReportedBaseURL("https://ntfy.example.com", serverID: server.id)
        let stored = try #require(try await store.server(id: server.id)?.ntfyServer)
        #expect(stored.hashBaseURL == "https://ntfy.example.com")

        // A row written before #49 could hold another host. Reading it back
        // still ignores that.
        try await store.setReportedBaseURL("https://192.168.1.5:8080", serverID: server.id)
        let old = try #require(try await store.server(id: server.id))
        #expect(old.ntfyServer?.hashBaseURL == "https://ntfy.example.com:443")
        #expect(old.serverAddresses == ["https://ntfy.example.com:443"])
    }

    @Test("Subscriptions dedupe per server, append in order, and validate the topic")
    func addSubscription() async throws {
        let (store, first) = try await makeStoreWithSubscription(topic: "one")
        let server = try #require(try await store.servers().first)

        let second = try await store.addSubscription(topic: "two", serverID: server.id)
        let again = try await store.addSubscription(topic: "one", serverID: server.id)

        #expect(again.id == first.id)
        #expect(try await store.subscriptions().map(\.topic) == ["one", "two"])
        #expect(second.sortOrder > first.sortOrder)
        await #expect(throws: PersistenceError.invalidTopic("has space")) {
            try await store.addSubscription(topic: "has space", serverID: server.id)
        }
        await #expect(throws: PersistenceError.self) {
            try await store.addSubscription(topic: "orphan", serverID: UUID())
        }
    }

    @Test("Renaming trims, and an empty name goes back to the topic")
    func rename() async throws {
        let (store, sub) = try await makeStoreWithSubscription(topic: "backups-7Qx2")

        try await store.rename(subscriptionID: sub.id, to: "  Backups ")
        #expect(try await store.subscription(id: sub.id)?.displayName == "Backups")

        try await store.rename(subscriptionID: sub.id, to: "   ")
        let reset = try #require(try await store.subscription(id: sub.id))
        #expect(reset.customDisplayName == nil)
        #expect(reset.displayName == "backups-7Qx2")
    }

    @Test("Reordering puts the named ids first and keeps the rest in order")
    func reorder() async throws {
        let (store, a) = try await makeStoreWithSubscription(topic: "a")
        let server = try #require(try await store.servers().first)
        let b = try await store.addSubscription(topic: "b", serverID: server.id)
        _ = try await store.addSubscription(topic: "c", serverID: server.id)

        try await store.reorderSubscriptions([b.id, a.id])

        #expect(try await store.subscriptions().map(\.topic) == ["b", "a", "c"])
    }

    @Test("Muting and a retention override are stored, and Never survives as -1")
    func muteAndRetention() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        try await store.setMuted(true, subscriptionID: sub.id)
        try await store.setRetentionOverride(.never, subscriptionID: sub.id)

        var stored = try #require(try await store.subscription(id: sub.id))
        #expect(stored.isMuted)
        #expect(stored.retentionOverrideDays == -1)
        #expect(stored.retentionOverride == .never)

        try await store.setRetentionOverride(nil, subscriptionID: sub.id)
        stored = try #require(try await store.subscription(id: sub.id))
        #expect(stored.retentionOverride == nil)
    }

    @Test("Deleting a subscription deletes its messages and reports their files")
    func deleteSubscription() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let attachment = NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png")
        try await store.upsert([Sample.message("a", attachment: attachment), Sample.message("b")], subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setAttachmentLocalPath("Attachments/a.png", id: MessageID(subscriptionID: sub.id, ntfyID: "a"))

        let removed = try await store.deleteSubscription(id: sub.id)

        #expect(removed == RemovalResult(messageCount: 2, attachmentLocalPaths: ["Attachments/a.png"]))
        #expect(try await store.subscriptions().isEmpty)
        #expect(try await store.messages(matching: MessageQuery()).isEmpty)
        #expect(try await store.unreadCounts() == .zero)
    }

    @Test("Deleting a server deletes its subscriptions and messages, and nothing else")
    func deleteServer() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let other = try await store.addServer(try NtfyServerURL("ntfy.sh"), authKind: .none, usesRelay: false)
        let kept = try await store.addSubscription(topic: "kept", serverID: other.id)
        try await store.upsert(Sample.messages(2), subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.upsert(Sample.messages(1), subscriptionID: kept.id, advancesSyncMarker: true)

        let removed = try await store.deleteServer(id: server.id)

        #expect(removed.messageCount == 2)
        #expect(try await store.servers().map(\.id) == [other.id])
        #expect(try await store.subscriptions().map(\.id) == [kept.id])
        #expect(try await store.unreadCounts().total == 1)
    }
}
