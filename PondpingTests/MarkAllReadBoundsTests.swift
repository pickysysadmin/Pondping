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

    private func makeSetup(markReadPageSize: Int = 1_000) async throws -> Setup {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory),
            now: { TestDate.storeNow },
            markReadPageSize: markReadPageSize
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
        let setup = try await makeSetup(markReadPageSize: 3)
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
        let setup = try await makeSetup(markReadPageSize: 2)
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
}
