//
//  FutureTimeTests.swift
//  PondpingTests
//

import CoreData
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Pondping

/// A message's time is limited to this device's clock as it's stored (#116),
/// so one from the future can't hold the top of the list or switch off what
/// the sync marker decides. Its order within its sequence, and against
/// tombstones, still goes by the server's own time.
@MainActor
@Suite("Future times")
struct FutureTimeTests {

    /// A clock the test moves by hand.
    private nonisolated final class Clock: Sendable {
        private let seconds = Mutex(FutureTimeTests.start)
        var now: Date { Date(timeIntervalSince1970: TimeInterval(seconds.withLock { $0 })) }
        func set(_ value: Int) { seconds.withLock { $0 = value } }
    }

    private nonisolated static let start = 1_900_000_000
    private nonisolated static let year = 365 * 86_400
    private static let limit = Date(timeIntervalSince1970: TimeInterval(start)).addingTimeInterval(SwiftDataStore.futureAllowance)

    private let clock = Clock()
    private let store: SwiftDataStore
    private let alerts: SubscriptionSnapshot

    init() async throws {
        let clock = clock
        store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { clock.now })
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
    }

    private func id(_ ntfyID: String) -> MessageID { MessageID(subscriptionID: alerts.id, ntfyID: ntfyID) }

    /// Newest first, as the list shows them.
    private func list() async throws -> [String] {
        try await store.messages(matching: MessageQuery(scope: .subscription(alerts.id))).map(\.ntfyID)
    }

    private func time(_ ntfyID: String) async throws -> Date? { try await store.message(id: id(ntfyID))?.time }

    @discardableResult
    private func push(_ message: NtfyMessage) async throws -> [MessageID] {
        try await store.upsert([message], subscriptionID: alerts.id, advancesSyncMarker: false).inserted
    }

    @discardableResult
    private func sync(_ messages: [NtfyMessage]) async throws -> [MessageID] {
        try await store.upsert(messages, subscriptionID: alerts.id, advancesSyncMarker: true).inserted
    }

    // MARK: - A message from the future

    @Test("A message dated a year ahead leaves the top of the list once the allowance has passed")
    func listOrder() async throws {
        try await sync([ntfyEvent("far", time: Self.start + Self.year)])
        #expect(try await time("far") == Self.limit)

        clock.set(Self.start + 60)
        try await sync([ntfyEvent("next", time: Self.start + 60)])

        #expect(try await list() == ["next", "far"])
        #expect(try await store.lastMessageID(for: alerts.id) == "next", "the marker moves on too")
    }

    @Test("Times up to the allowance ahead, and past ones, are kept as the server sent them")
    func honestTimesKept() async throws {
        let ahead = Self.start + Int(SwiftDataStore.futureAllowance)
        try await sync([ntfyEvent("old", time: 1_000), ntfyEvent("ahead", time: ahead)])

        #expect(try await time("old") == Date(timeIntervalSince1970: 1_000))
        #expect(try await time("ahead") == Date(timeIntervalSince1970: TimeInterval(ahead)))
    }

    // THREAT-MODEL I6c
    @Test("A message dated a year ahead doesn't let deleted messages back in")
    func tombstonesHold() async throws {
        let near = ntfyEvent("near", time: Self.start - 10)
        let old = ntfyEvent("old", time: Self.start - 1_000)
        try await sync([old, near])
        _ = try await store.deleteMessages([id("old"), id("near")], sendsToServer: false)

        try await sync([ntfyEvent("far", time: Self.start + Self.year)])

        #expect(try await push(old).isEmpty, "behind the marker, which still counts")
        #expect(try await push(near).isEmpty, "its tombstone is still there")
        #expect(try await list() == ["far"])
    }

    // THREAT-MODEL I6c
    @Test("A deleted message from the future stays deleted after the marker passes it",
          arguments: [false, true])
    func deletedFutureMessage(byRetention: Bool) async throws {
        let far = ntfyEvent("far", time: Self.start + Self.year)
        try await sync([far])
        if byRetention {
            try await store.setRead([id("far")], true)
            clock.set(Self.start + 1_000)
            try await sync([ntfyEvent("next", time: Self.start + 1_000)])
            try await store.deleteAllRead()
        } else {
            _ = try await store.deleteMessages([id("far")], sendsToServer: false)
            clock.set(Self.start + 1_000)
            try await sync([ntfyEvent("next", time: Self.start + 1_000)])
        }

        #expect(try await push(far).isEmpty)
        #expect(try await sync([far]).isEmpty)
        #expect(try await list() == ["next"])
    }

    @Test("Messages from the future don't lead the outbox or the download queue")
    func queues() async throws {
        func event(_ id: String, _ time: Int) -> NtfyMessage {
            var message = ntfyEvent(id, time: time)
            message.attachment = NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/\(id).png")
            return message
        }
        try await sync([event("far", Self.start + Self.year)])
        clock.set(Self.start + 60)
        try await sync([event("next", Self.start + 60)])

        #expect(try await store.allAwaitingAttachment(now: clock.now).map(\.id.ntfyID) == ["next", "far"])
        try await store.setRead([id("far"), id("next")], true)
        #expect(try await store.pendingClears(limit: 10).map(\.sequenceID) == ["next", "far"])
        _ = try await store.deleteMessages([id("far"), id("next")], sendsToServer: true)
        #expect(try await store.pendingDeletes(deletedBefore: .distantFuture, limit: 10).map(\.sequenceID) == ["next", "far"])
    }

    // MARK: - Delivered again

    @Test("Delivering a message from the future again leaves its time, place and the marker alone")
    func redelivery() async throws {
        let far = ntfyEvent("far", time: Self.start + Self.year)
        try await sync([far])
        clock.set(Self.start + 60)
        try await sync([ntfyEvent("next", time: Self.start + 60)])
        clock.set(Self.start + 600)

        #expect(try await push(far).isEmpty)
        #expect(try await sync([far]).isEmpty)

        #expect(try await time("far") == Self.limit)
        #expect(try await list() == ["next", "far"])
        #expect(try await store.lastMessageID(for: alerts.id) == "next")
    }

    // THREAT-MODEL I6d
    @Test("An old version from the future doesn't replace its update when it's delivered again")
    func oldVersionAfterUpdate() async throws {
        let old = ntfyEvent("v1", sequenceID: "s", time: Self.start + Self.year, message: "firing")
        try await sync([old])
        clock.set(Self.start + 60)
        try await sync([ntfyEvent("v2", sequenceID: "s", time: Self.start + Self.year + 1, message: "resolved")])
        // Late enough that limiting it now would give a later time than v2 has.
        clock.set(Self.start + 600)

        #expect(try await push(old).isEmpty)
        #expect(try await sync([old]).isEmpty)
        #expect(try await list() == ["v2"])
        #expect(try await store.message(id: id("v2"))?.body == "resolved")
    }

    // THREAT-MODEL I6d
    @Test("Deletes and clears are weighed against the server's own time, not the limited one")
    func deletesAndClears() async throws {
        let sent = Self.start + Self.year
        try await sync([ntfyEvent("far", time: sent)])
        // Later than the stored time, but older than the message.
        let older = ["far": Date(timeIntervalSince1970: TimeInterval(sent - 1))]
        try await store.markRead(clearedAt: older, subscriptionID: alerts.id)
        try await store.deleteMessages(deletedAt: older, subscriptionID: alerts.id)
        #expect(try await store.message(id: id("far"))?.isRead == false)

        let newer = ["far": Date(timeIntervalSince1970: TimeInterval(sent + 1))]
        try await store.deleteMessages(deletedAt: newer, subscriptionID: alerts.id)
        #expect(try await list().isEmpty)
        #expect(try await push(ntfyEvent("far", time: sent)).isEmpty, "the server still returns it by id")
    }

    @Test("Undoing a delete keeps the server's own time")
    func undo() async throws {
        let old = ntfyEvent("v1", sequenceID: "s", time: Self.start + Self.year)
        try await sync([old, ntfyEvent("v2", sequenceID: "s", time: Self.start + Self.year + 1)])
        try await store.restore(try await store.deleteMessages([id("v2")], sendsToServer: false))
        clock.set(Self.start + 600)

        #expect(try await push(old).isEmpty)
        #expect(try await list() == ["v2"])
    }

    // MARK: - Clocks that are wrong

    @Test("A slow device clock loses nothing, keeps the order and still notifies", arguments: [600, 30 * 86_400])
    func slowDeviceClock(slowBy: Int) async throws {
        // Stored while the clock was right.
        try await sync([ntfyEvent("before", time: Self.start)])
        clock.set(Self.start - slowBy)

        let poll = (1...5).map { ntfyEvent("p\($0)", time: Self.start + $0) }
        #expect(try await sync(poll).count == 5)
        #expect(try await push(ntfyEvent("pushed", time: Self.start + 10)).count == 1, "the extension shows it")
        try await sync([ntfyEvent("pushed", time: Self.start + 10), ntfyEvent("live", time: Self.start + 20)])
        #expect(try await list() == ["live", "pushed", "p5", "p4", "p3", "p2", "p1", "before"])

        // Put right: nothing sent since is taken for a removed message.
        clock.set(Self.start + 60)
        #expect(try await sync([ntfyEvent("after", time: Self.start + 30)]).count == 1)
        #expect(try await list().count == 9)
    }

    @Test("A device clock put back doesn't leave the marker keeping new messages out")
    func fastDeviceClock() async throws {
        clock.set(Self.start + 86_400)
        try await sync([ntfyEvent("ahead", time: Self.start + 86_400)])
        clock.set(Self.start)

        #expect(try await push(ntfyEvent("next", time: Self.start)).count == 1)
    }

    @Test("A late message is still stored after one from the future")
    func lateArrival() async throws {
        #expect(SwiftDataStore.futureAllowance < SwiftDataStore.lateArrivalAllowance)
        try await sync([ntfyEvent("far", time: Self.start + Self.year)])

        // A scheduled message, 10 s behind on ntfy's timer.
        #expect(try await sync([ntfyEvent("late", time: Self.start - 10)]).count == 1)
    }

    // MARK: - Stores from before V4

    @Test("The third schema still describes the stores it wrote")
    func thirdSchemaIsFrozen() throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        try writeThirdSchema(to: file.url) { _ in }

        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: file.url)
        let hashes = try #require(metadata[NSStoreModelVersionHashesKey] as? [String: Data])
        // Recorded from a store written at d744bfe, before V4.
        #expect(hashes.mapValues { $0.base64EncodedString() } == [
            "DeletedMessage": "zPhDskvDgvReMiCHZ4lpWyoU42Jt7m3uFjSevlUw5HU=",
            "Message": "zntQ2XFPMRpAncNSmcuoJcwUy33+QKYuEDN1U+cyeTA=",
            "PendingClear": "0cntg9LH1IKIjt4rD8s8BOdsIkQAR6gFBL3Jb9NyPD0=",
            "Server": "vO/k38IQVPS2yTUiLjKo6Hjk6H9B1ORHzR6H9t4v6CY=",
            "Subscription": "3SsRXBpiNviiAc3GoZ24AzqieA8EHOTIwgpDOVcQ0yo=",
        ])
    }

    @Test("Opening a store from the third schema limits the future times in it, once, and keeps the rest")
    func migratesFromV3() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let subscriptionID = UUID()
        let serverID = UUID()
        // The migration uses the real clock.
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        let future = Date(timeIntervalSince1970: 32_503_680_000)
        try writeThirdSchema(to: file.url) { context in
            context.insert(Server(id: serverID, baseURL: "https://ntfy.example.com"))
            context.insert(Subscription(
                id: subscriptionID, serverID: serverID, topic: "alerts", lastReadMessageID: "f0", lastReadAt: future,
                newestMessageID: "f0", newestMessageTime: future
            ))
            context.insert(PondpingSchemaV3.Message(subscriptionID: subscriptionID, ntfyID: "past", time: past, body: "kept"))
            // More than one page.
            for index in 0..<600 {
                context.insert(PondpingSchemaV3.Message(
                    subscriptionID: subscriptionID, ntfyID: "f\(index)", time: future.addingTimeInterval(TimeInterval(index))
                ))
            }
            context.insert(PondpingSchemaV3.DeletedMessage(
                subscriptionID: subscriptionID, sequenceID: "gone", ntfyID: "gone", messageTime: future,
                deletedAt: past, awaitsServerDelete: false
            ))
            context.insert(PendingClear(subscriptionID: subscriptionID, sequenceID: "f0", messageTime: future))
        }

        let store = SwiftDataStore(modelContainer: try PondpingSchema.container(.file(file.url)), alerted: nil)
        let limit = Date.now.addingTimeInterval(SwiftDataStore.futureAllowance)

        let rows = try await store.messages(matching: MessageQuery(scope: .subscription(subscriptionID)))
        #expect(rows.map(\.ntfyID) == (0..<600).reversed().map { "f\($0)" } + ["past"], "in the order they had")
        #expect(rows.allSatisfy { $0.time <= limit })
        #expect(rows.last?.time == past)
        #expect(rows.last?.body == "kept")
        let subscription = try #require(try await store.subscription(id: subscriptionID))
        #expect(try #require(subscription.newestMessageTime) <= limit)
        #expect(try #require(subscription.lastReadAt) <= limit)
        let context = ModelContext(store.modelContainer)
        #expect(try context.fetch(FetchDescriptor<PendingClear>()).allSatisfy { $0.messageTime <= limit })

        // The server's own times still decide what's a repeat.
        let gone = ntfyEvent("gone", time: Int(future.timeIntervalSince1970))
        let repeated = ntfyEvent("f5", time: Int(future.timeIntervalSince1970) + 5)
        #expect(try await store.upsert([gone, repeated], subscriptionID: subscriptionID, advancesSyncMarker: true).inserted.isEmpty)
        #expect(try await store.messages(matching: MessageQuery(scope: .subscription(subscriptionID))).map(\.ntfyID) == rows.map(\.ntfyID))
    }

    /// The later stages run in one open here, and Core Data logs "Migration was
    /// completed by another client" for the oldest, so this checks that none
    /// was skipped and no row was lost.
    @Test("A store from the first or second schema gets there too", arguments: [1, 2])
    func migratesFromOlder(version: Int) async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let subscriptionID = UUID()
        let future = Date(timeIntervalSince1970: 32_503_680_000)
        do {
            let schema = version == 1
                ? Schema(versionedSchema: PondpingSchemaV1.self) : Schema(versionedSchema: PondpingSchemaV2.self)
            let context = ModelContext(try ModelContainer(
                for: schema, configurations: ModelConfiguration(url: file.url, cloudKitDatabase: .none)
            ))
            context.insert(PondpingSchemaV3.Message(subscriptionID: subscriptionID, ntfyID: "past", time: TestDate.daysAgo(100)))
            context.insert(PondpingSchemaV3.Message(subscriptionID: subscriptionID, ntfyID: "far", time: future))
            try context.save()
        }

        // Twice: the second open must find nothing left to do.
        for _ in 0..<2 {
            let context = ModelContext(try PondpingSchema.container(.file(file.url)))
            let rows = try context.fetch(FetchDescriptor<Message>(sortBy: [SortDescriptor(\.time)]))
            #expect(rows.map(\.ntfyID) == ["past", "far"])
            #expect(rows.first?.time == TestDate.daysAgo(100))
            #expect(try #require(rows.last).time <= Date.now.addingTimeInterval(SwiftDataStore.futureAllowance))
            #expect(rows.last?.originalTime == future)
        }
    }

    private func writeThirdSchema(to url: URL, _ fill: (ModelContext) -> Void) throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: PondpingSchemaV3.self),
            configurations: ModelConfiguration(url: url, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        fill(context)
        try context.save()
    }
}
