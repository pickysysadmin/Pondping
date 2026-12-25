//
//  MarkAllReadBoundsTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The third audit's Mark All as Read findings (#83): marked in pages of
/// light rows (X-af035b97cf), and a cutoff for each topic, so one server's
/// future `time` can't mark another server's unseen messages (X-91994487c7).
@Suite("Mark all as read: pages and per-topic cutoffs")
struct MarkAllReadBoundsTests {

    /// 2100-01-01: a compromised server's far-future `time`.
    private static let future = Date(timeIntervalSince1970: 4_102_444_800)
    /// What it's stored as (#116): still far past every other message here.
    private static let futureStored = TestDate.storeNow.addingTimeInterval(SwiftDataStore.futureAllowance)

    /// Topic `a` on one server and `b` on another.
    private struct Setup {
        let store: SwiftDataStore
        let a: SubscriptionSnapshot
        let b: SubscriptionSnapshot

        func isRead(_ subscription: SubscriptionSnapshot, _ ntfyID: String) async throws -> Bool {
            try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: ntfyID))).isRead
        }
    }

    private func makeSetup(pageSize: Int = 1_000) async throws -> Setup {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory), alerted: nil,
            now: { TestDate.storeNow },
            pageSize: pageSize
        )
        let serverA = try await store.addServer(try NtfyServerURL("https://ntfy.a.example"), authKind: .none, usesRelay: true)
        let serverB = try await store.addServer(try NtfyServerURL("https://ntfy.b.example"), authKind: .none, usesRelay: true)
        let a = try await store.addSubscription(topic: "a", serverID: serverA.id)
        let b = try await store.addSubscription(topic: "b", serverID: serverB.id)
        return Setup(store: store, a: a, b: b)
    }

    private func message(_ id: String, at time: Date, priority: Int? = nil) -> NtfyMessage {
        NtfyMessage(id: id, time: time, event: .message, topic: "t", title: id, message: "Body", priority: priority)
    }

    // MARK: - X-af035b97cf: pages

    // THREAT-MODEL G3
    @Test("Mark all read works in pages, and still marks, clears and moves markers for every row")
    func X_af035b97cf_marksInPages() async throws {
        let setup = try await makeSetup(pageSize: 3)
        let a = (0..<8).map { message("a\($0)", at: TestDate.reference.addingTimeInterval(Double($0) * 60)) }
        let b = (0..<5).map { message("b\($0)", at: TestDate.reference.addingTimeInterval(Double($0) * 60 + 30)) }
        try await setup.store.upsert(a, subscriptionID: setup.a.id, advancesSyncMarker: true)
        try await setup.store.upsert(b, subscriptionID: setup.b.id, advancesSyncMarker: true)
        // One read already: it isn't marked again or queued a second clear.
        try await setup.store.setRead([MessageID(subscriptionID: setup.a.id, ntfyID: "a2")], true)

        try await setup.store.markAllRead(through: try await setup.store.readCutoffs(in: .all, includingMuted: true))

        #expect(try await setup.store.unreadCounts().total == 0)
        #expect(await setup.store.largestMarkReadPage == 3, "no page held more than the page size")
        #expect(try await setup.store.pendingClears(limit: 100).count == 13, "one clear for each message")
        #expect(try await setup.store.lastReadMarker(for: setup.a.id)?.messageID == "a7")
        #expect(try await setup.store.lastReadMarker(for: setup.b.id)?.messageID == "b4")
    }

    @Test("A page boundary doesn't stop the mark at the cutoff")
    func X_af035b97cf_pagesStopAtCutoff() async throws {
        let setup = try await makeSetup(pageSize: 2)
        let a = (0..<7).map { message("a\($0)", at: TestDate.reference.addingTimeInterval(Double($0) * 60)) }
        try await setup.store.upsert(a, subscriptionID: setup.a.id, advancesSyncMarker: true)

        try await setup.store.markAllRead(through: ReadCutoffs(bySubscription: [
            setup.a.id: TestDate.reference.addingTimeInterval(4 * 60),
        ]))

        for id in ["a0", "a1", "a2", "a3", "a4"] {
            #expect(try await setup.isRead(setup.a, id), "\(id) is at or before the cutoff")
        }
        #expect(try await !setup.isRead(setup.a, "a5"))
        #expect(try await !setup.isRead(setup.a, "a6"))
        #expect(try await setup.store.lastReadMarker(for: setup.a.id)?.messageID == "a4")
    }

    // MARK: - X-91994487c7: a cutoff for each topic

    // THREAT-MODEL I5
    @Test("One server's future time doesn't mark another server's message that arrived after the list loaded")
    func X_91994487c7_listCutoffPerTopic() async throws {
        let setup = try await makeSetup()
        try await setup.store.upsert([message("far", at: Self.future)], subscriptionID: setup.a.id, advancesSyncMarker: true)
        try await setup.store.upsert([message("b0", at: TestDate.reference)], subscriptionID: setup.b.id, advancesSyncMarker: true)

        let model = MessageListModel(messages: setup.store, searchDelay: .zero)
        _ = model.setScope(.all)
        await model.load()
        // Server B's message lands after the draw, so the reader never saw it.
        try await setup.store.upsert(
            [message("late", at: TestDate.reference.addingTimeInterval(600))],
            subscriptionID: setup.b.id,
            advancesSyncMarker: true
        )

        await model.markAllRead()

        #expect(try await !setup.isRead(setup.b, "late"), "past B's own cutoff, whatever A's time says")
        #expect(try await setup.isRead(setup.b, "b0"))
        #expect(try await setup.isRead(setup.a, "far"), "a topic's own future message is still marked: the cutoff itself isn't clamped")
        #expect(try await setup.store.lastReadMarker(for: setup.b.id)?.messageID == "b0")
        #expect(try await setup.store.pendingClears(limit: 100).count == 2, "no clear for the unseen message")
    }

    // THREAT-MODEL I5
    @Test("The sidebar's All Topics and inbox marks take each topic's own newest")
    func X_91994487c7_sidebarCutoffPerTopic() async throws {
        let setup = try await makeSetup()
        try await setup.store.upsert(
            [message("far", at: Self.future, priority: 5)],
            subscriptionID: setup.a.id,
            advancesSyncMarker: true
        )
        try await setup.store.upsert([
            message("b5", at: TestDate.reference, priority: 5),
            message("b3", at: TestDate.reference.addingTimeInterval(60), priority: 3),
        ], subscriptionID: setup.b.id, advancesSyncMarker: true)

        let all = try await setup.store.readCutoffs(in: .all, includingMuted: true)
        #expect(all.bySubscription == [setup.a.id: Self.futureStored, setup.b.id: TestDate.reference.addingTimeInterval(60)])
        #expect(all.priority == nil)

        let urgent = try await setup.store.readCutoffs(in: .priority(5), includingMuted: true)
        #expect(urgent.bySubscription == [setup.a.id: Self.futureStored, setup.b.id: TestDate.reference])
        #expect(urgent.priority == 5)

        // A muted topic is left out of an inbox that leaves muted topics out.
        try await setup.store.setMuted(true, subscriptionID: setup.a.id)
        let unmuted = try await setup.store.readCutoffs(in: .priority(5), includingMuted: false)
        #expect(unmuted.bySubscription == [setup.b.id: TestDate.reference])

        // Through the sidebar's path, with an urgent message on B arriving
        // between its read of the cutoffs and the mark.
        try await setup.store.upsert(
            [message("late", at: TestDate.reference.addingTimeInterval(600), priority: 5)],
            subscriptionID: setup.b.id,
            advancesSyncMarker: true
        )
        try await setup.store.markAllRead(through: urgent)
        #expect(try await setup.isRead(setup.b, "b5"))
        #expect(try await !setup.isRead(setup.b, "late"), "past B's own cutoff")
        #expect(try await !setup.isRead(setup.b, "b3"), "another priority")
        #expect(try await setup.isRead(setup.a, "far"))
    }

    // MARK: - #140: what was stored when the cutoffs were read

    /// The confirmation is open when a message arrives that the cutoff's time
    /// alone would cover: ntfy's times are whole seconds.
    // THREAT-MODEL I5
    @Test("A message stored after the confirmation opened stays unread, whatever its time (#140)",
          arguments: [0.0, -60.0])
    func issue140_lateArrivalWithinCutoff(offset: TimeInterval) async throws {
        let setup = try await makeSetup()
        let newest = TestDate.reference.addingTimeInterval(600)
        try await setup.store.upsert(
            [message("first", at: TestDate.reference), message("newest", at: newest)],
            subscriptionID: setup.a.id, advancesSyncMarker: true
        )
        let model = MessageListModel(messages: setup.store, searchDelay: .zero)
        _ = model.setScope(.subscription(setup.a.id))
        await model.load()
        let choice = try #require(model.markAllChoice)

        try await setup.store.upsert(
            [message("late", at: newest.addingTimeInterval(offset))], subscriptionID: setup.a.id, advancesSyncMarker: true
        )
        await model.markAllRead(choice)

        #expect(try await !setup.isRead(setup.a, "late"), "the reader never saw it")
        #expect(try await setup.isRead(setup.a, "first"))
        #expect(try await setup.isRead(setup.a, "newest"), "the newest one listed is still marked")
        #expect(try await Set(setup.store.pendingClears(limit: 100).map(\.sequenceID)) == ["first", "newest"])
    }

    /// The newest one listed is deleted before the mark, so the unseen one is
    /// the newest left within the cutoff.
    @Test("The last-read marker doesn't go to a message stored after the cutoffs were read (#140)")
    func issue140_markerStaysOnWhatWasListed() async throws {
        let setup = try await makeSetup()
        let newest = TestDate.reference.addingTimeInterval(600)
        try await setup.store.upsert(
            [message("first", at: TestDate.reference), message("newest", at: newest)],
            subscriptionID: setup.a.id, advancesSyncMarker: true
        )
        let cutoffs = try await setup.store.readCutoffs(in: .all, includingMuted: true)
        try await setup.store.upsert(
            [message("late", at: newest.addingTimeInterval(-60))], subscriptionID: setup.a.id, advancesSyncMarker: true
        )
        _ = try await setup.store.deleteMessages(
            [MessageID(subscriptionID: setup.a.id, ntfyID: "newest")], sendsToServer: false
        )

        try await setup.store.markAllRead(through: cutoffs)

        #expect(try await setup.store.lastReadMarker(for: setup.a.id)?.messageID == "first")
    }

    @Test("A server's merged cutoffs keep the earliest row limit (#140)")
    func issue140_mergeKeepsEarliestRow() async throws {
        let setup = try await makeSetup()
        try await setup.store.upsert([message("a0", at: TestDate.reference)], subscriptionID: setup.a.id, advancesSyncMarker: true)
        var cutoffs = ReadCutoffs()
        cutoffs.merge(try await setup.store.readCutoffs(in: .subscription(setup.a.id), includingMuted: true))
        try await setup.store.upsert([
            message("late", at: TestDate.reference),
        ], subscriptionID: setup.a.id, advancesSyncMarker: true)
        cutoffs.merge(try await setup.store.readCutoffs(in: .subscription(setup.b.id), includingMuted: true))

        try await setup.store.markAllRead(through: cutoffs)

        #expect(try await setup.isRead(setup.a, "a0"))
        #expect(try await !setup.isRead(setup.a, "late"))
    }
}
