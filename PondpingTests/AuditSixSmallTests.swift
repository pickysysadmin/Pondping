//
//  AuditSixSmallTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// Mark All as Read's fix from the sixth security audit (#138). The other
/// three are in `MessageTextTests`, `ReplayedPushTests` and
/// `LinkSheetClickTests`.
@Suite("Audit 6 small fixes", .serialized)
@MainActor
struct AuditSixSmallTests {

    /// What stores a message in the middle of a load.
    private nonisolated final class Arrival: @unchecked Sendable {
        var work: Task<Void, Error>?
    }

    /// A search, because it lets other work into the store between its chunks,
    /// which is where the message arrives. It's newer than the chunk already
    /// searched, so the list never shows it.
    // THREAT-MODEL I5
    @Test("F-0d4ed5c83f: a message stored while the list loads is never marked read unseen (#138)",
          .timeLimit(.minutes(1)))
    func f_0d4ed5c83f_arrivalDuringLoad() async throws {
        let (store, topic) = try await makeStoreWithSubscription()
        let context = ModelContext(store.modelContainer)
        // Two chunks, so the search suspends once.
        let count = SwiftDataStore.searchChunkSize + 1
        for index in 0..<count {
            context.insert(Message(
                subscriptionID: topic.id, ntfyID: "m\(index)",
                time: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)), body: "body"
            ))
        }
        try context.save()
        let arrival = Arrival()
        let topicID = topic.id
        await store.observeSearchChunks { chunk in
            guard chunk == 1 else { return }
            arrival.work = Task(priority: .high) {
                try await store.upsert(
                    [ntfyEvent("late", time: 1_700_100_000)], subscriptionID: topicID, advancesSyncMarker: true
                )
            }
            // Holds the store until that task is waiting for it.
            Thread.sleep(forTimeInterval: 0.3)
        }
        let model = MessageListModel(messages: store, searchDelay: .zero)
        model.setScope(.subscription(topicID))
        // Matches only the oldest, so the search has to read both chunks.
        try await store.upsert(
            [ntfyEvent("oldest", time: 1_699_999_000, message: "needle")], subscriptionID: topicID, advancesSyncMarker: false
        )
        model.searchText = "needle"
        await model.load()
        try await #require(arrival.work).value
        #expect(!model.rowIDs.contains { $0.ntfyID == "late" }, "or this shows nothing")

        #expect(model.scopeUnreadCount == count + 1, "what the button would mark, without the late one")
        let choice = try #require(model.markAllChoice)
        await model.markAllRead(choice)

        let late = MessageID(subscriptionID: topicID, ntfyID: "late")
        #expect(try await store.message(id: late)?.isRead == false)
        #expect(try await store.unreadCounts().total == 1, "the rest were marked")
        let clears = try await store.pendingClears(limit: 5_000)
        #expect(!clears.contains { $0.sequenceID == "late" })
    }
}
