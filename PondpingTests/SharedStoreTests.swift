//
//  SharedStoreTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The app and the Notification Service Extension (#12) each open their own
/// `ModelContainer` on the App Group file. Two containers on one file in this
/// process stand in for the two processes: neither shares a context or a cache
/// with the other, only the file. (#4)
@Suite("Store shared between processes")
struct SharedStoreTests {

    @Test("A message the extension writes is visible to the app")
    func extensionWriteReachesApp() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let app = try file.makeStore()
        let server = try await app.addServer(try NtfyServerURL("ntfy.example.com"), authKind: .none, usesRelay: true)
        let sub = try await app.addSubscription(topic: "alerts", serverID: server.id)
        // The app has already read the store once, so it has a live context.
        #expect(try await app.unreadCounts() == .zero)

        let nse = try file.makeStore()
        #expect(try await nse.subscriptions().map(\.id) == [sub.id])
        try await nse.upsert([Sample.message("pushed")], subscriptionID: sub.id, advancesSyncMarker: false)

        #expect(try await app.unreadCounts().total == 1)
        #expect(try await app.messages(matching: MessageQuery()).map(\.ntfyID) == ["pushed"])
    }

    @Test("Both processes writing the same message leave one row")
    func bothWriteSameMessage() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let app = try file.makeStore()
        let server = try await app.addServer(try NtfyServerURL("ntfy.example.com"), authKind: .none, usesRelay: true)
        let sub = try await app.addSubscription(topic: "alerts", serverID: server.id)
        let nse = try file.makeStore()

        let fromExtension = try await nse.upsert([Sample.message("m")], subscriptionID: sub.id, advancesSyncMarker: false)
        let fromStream = try await app.upsert([Sample.message("m")], subscriptionID: sub.id, advancesSyncMarker: true)

        #expect(fromExtension.inserted.count == 1)
        #expect(fromStream.inserted.isEmpty)
        #expect(try await app.rowCount(MessageID(subscriptionID: sub.id, ntfyID: "m")) == 1)
    }

    @Test("Writes survive reopening the file")
    func survivesReopen() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let subscriptionID: UUID
        do {
            let store = try file.makeStore()
            let server = try await store.addServer(try NtfyServerURL("ntfy.example.com"), authKind: .basic, usesRelay: true)
            subscriptionID = try await store.addSubscription(topic: "alerts", serverID: server.id).id
            try await store.upsert(Sample.messages(2), subscriptionID: subscriptionID, advancesSyncMarker: true)
        }

        let reopened = try file.makeStore()

        #expect(try await reopened.servers().first?.authKind == .basic)
        #expect(try await reopened.unreadCounts().count(for: subscriptionID) == 2)
        #expect(try await reopened.lastMessageID(for: subscriptionID) == "m1")
    }
}
