//
//  PersistenceSupport.swift
//  PondpingTests
//

import Foundation
import SwiftData
@testable import Pondping

/// A store over a fresh in-memory container. (#4)
nonisolated func makeTestStore() throws -> SwiftDataStore {
    SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
}

extension SwiftDataStore {
    /// The whole download queue, page by page, for tests that check what's
    /// in it. The app never reads it whole (#82).
    func allAwaitingAttachment(now: Date) throws -> [PendingAttachment] {
        var items: [PendingAttachment] = []
        var offset = 0
        while true {
            let page = try messagesAwaitingAttachment(in: nil, now: now, offset: offset, limit: 100)
            items += page.items
            guard page.fetched == 100 else { return items }
            offset += page.fetched
        }
    }
}

extension MessageStore {
    /// Every topic in `scope` marked up to one `cutoff`, for tests that
    /// don't care where each topic's own cutoff falls. The app never uses
    /// one cutoff across topics: a server's future `time` would carry it
    /// past another server's messages (#83).
    func markAllRead(in scope: MessageScope, includingMuted: Bool = true, through cutoff: Date) async throws {
        var cutoffs = try await readCutoffs(in: scope, includingMuted: includingMuted)
        cutoffs.bySubscription = cutoffs.bySubscription.mapValues { _ in cutoff }
        try await markAllRead(through: cutoffs)
    }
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

    func makeStore(alerted: AlertedMessages? = nil) throws -> SwiftDataStore {
        SwiftDataStore(modelContainer: try PondpingSchema.container(.file(url)), alerted: alerted, now: { TestDate.storeNow })
    }

    /// The alert record beside the store, as in the App Group (#119).
    func alertRecord(now: @escaping @Sendable () -> Date = { TestDate.storeNow }) -> AlertedMessages {
        AlertedMessages(directory: directory.appending(path: AlertedMessages.folderName), now: now)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

extension SwiftDataStore {
    /// Records a downloaded attachment against whatever URL the row has, for
    /// tests that only need a path in place.
    func setAttachmentLocalPath(_ path: String?, id: MessageID) throws {
        guard let url = try message(id: id)?.attachment?.url else { return }
        try setAttachmentLocalPath(path, id: id, attachmentURL: url)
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
        tags: [String] = [],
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
            tags: tags,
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

    /// The test store's clock (#84), after every fixture time, so `upsert`
    /// treats a marker at `reference` as in the past whatever today's date.
    static let storeNow = Date(timeIntervalSince1970: 1_900_000_000)

    static func daysAgo(_ days: Double) -> Date {
        reference.addingTimeInterval(-days * 86_400)
    }
}

extension MessageListModel {
    /// The bar's Mark All as Read opened and confirmed at once.
    @MainActor
    func markAllRead() async {
        guard let choice = markAllChoice else { return }
        await markAllRead(choice)
    }
}

extension AllReadMarker {
    /// `list`'s Mark All as Read opened and confirmed at once.
    @MainActor
    func markOpenListRead(_ list: MessageListModel) async {
        guard let choice = list.markAllChoice else { return }
        await markOpenListRead(choice)
    }
}
