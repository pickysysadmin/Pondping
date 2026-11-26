//
//  PersistenceSupport.swift
//  PondpingTests
//

import Foundation
import SwiftData
@testable import Pondping

/// A store over a fresh in-memory container. (#4)
nonisolated func makeTestStore() throws -> SwiftDataStore {
    SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory))
}

/// A store with one server and one subscription on it, which is what most
/// message tests start from.
nonisolated func makeStoreWithSubscription(
    topic: String = "alerts"
) async throws -> (SwiftDataStore, SubscriptionSnapshot) {
    let store = try makeTestStore()
    let server = try await store.addServer(
        try NtfyServerURL("https://ntfy.example.com"),
        authKind: .none,
        usesRelay: true
    )
    let subscription = try await store.addSubscription(topic: topic, serverID: server.id)
    return (store, subscription)
}

/// A store file in its own temporary directory, removed by `remove()`. Two
/// containers opened on `url` stand in for the app and the Notification
/// Service Extension.
nonisolated struct TemporaryStoreFile {
    let directory: URL
    var url: URL { directory.appending(path: "Pondping.store") }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "PondpingTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func makeStore() throws -> SwiftDataStore {
        SwiftDataStore(modelContainer: try PondpingSchema.container(.file(url)))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

extension SwiftDataStore {
    /// Records a downloaded attachment. #10 adds the real method. Until then,
    /// reaching through `modelContext` stays in the test target rather than
    /// becoming store API nothing ships to.
    func setAttachmentLocalPath(_ path: String?, id: MessageID) throws {
        let subscriptionID = id.subscriptionID
        let ntfyID = id.ntfyID
        let rows = try modelContext.fetch(FetchDescriptor<Message>(
            predicate: #Predicate { $0.subscriptionID == subscriptionID && $0.ntfyID == ntfyID }
        ))
        for row in rows { row.attachmentLocalPath = path }
        try modelContext.save()
    }

    /// How many `Message` rows exist for a key, ignoring the store's own
    /// dedupe, so a test can prove there's exactly one.
    func rowCount(_ id: MessageID) throws -> Int {
        let subscriptionID = id.subscriptionID
        let ntfyID = id.ntfyID
        return try modelContext.fetchCount(FetchDescriptor<Message>(
            predicate: #Predicate { $0.subscriptionID == subscriptionID && $0.ntfyID == ntfyID }
        ))
    }
}

/// Builders for received messages.
nonisolated enum Sample {

    static func message(
        _ id: String,
        at time: Date = TestDate.reference,
        title: String? = "Title",
        body: String = "Body",
        event: NtfyEvent = .message,
        attachment: NtfyAttachment? = nil
    ) -> NtfyMessage {
        NtfyMessage(
            id: id,
            time: time,
            event: event,
            topic: "alerts",
            title: title,
            message: body,
            attachment: attachment
        )
    }

    /// `count` messages a minute apart, oldest first (the order a poll returns
    /// them), with ids `m0`, `m1`, …
    static func messages(_ count: Int, from start: Date = TestDate.reference) -> [NtfyMessage] {
        (0..<count).map { message("m\($0)", at: start.addingTimeInterval(Double($0) * 60)) }
    }
}

/// Days relative to a fixed instant, so no test depends on the wall clock.
nonisolated enum TestDate {
    static let reference = Date(timeIntervalSince1970: 1_800_000_000)

    static func daysAgo(_ days: Double) -> Date {
        reference.addingTimeInterval(-days * 86_400)
    }
}
