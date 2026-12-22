//
//  MessageStoreTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

@Suite("Message store")
struct MessageStoreTests {

    // MARK: - Upsert and dedupe

    @Test("Upsert inserts messages and reports which were new")
    func upsertInserts() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        let result = try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)

        #expect(result.inserted.map(\.ntfyID) == ["m0", "m1", "m2"])
        let stored = try await store.messages(matching: MessageQuery(scope: .subscription(sub.id)))
        // Newest first.
        #expect(stored.map(\.ntfyID) == ["m2", "m1", "m0"])
    }

    @Test("A re-delivered message updates its row instead of adding one")
    func redeliveryDedupes() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert([Sample.message("a")], subscriptionID: sub.id, advancesSyncMarker: true)

        let second = try await store.upsert(
            [Sample.message("a", title: "Edited"), Sample.message("b")],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )

        #expect(second.inserted.map(\.ntfyID) == ["b"])
        let id = MessageID(subscriptionID: sub.id, ntfyID: "a")
        #expect(try await store.rowCount(id) == 1)
        #expect(try await store.message(id: id)?.title == "Edited")
    }

    @Test("A batch that repeats an id inserts it once")
    func batchDedupes() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        let result = try await store.upsert(
            [Sample.message("a"), Sample.message("a", title: "Later")],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )

        #expect(result.inserted.count == 1)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "a")
        #expect(try await store.rowCount(id) == 1)
        #expect(try await store.message(id: id)?.title == "Later")
    }

    @Test("Read state and a downloaded attachment survive a re-delivery")
    func redeliveryKeepsLocalState() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let attachment = NtfyAttachment(name: "a.png", type: "image/png", size: 10, url: "https://ntfy.example.com/file/a.png")
        try await store.upsert([Sample.message("a", attachment: attachment)], subscriptionID: sub.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "a")
        try await store.setRead(id, true)
        try await store.setAttachmentLocalPath("Attachments/a.png", id: id)

        try await store.upsert([Sample.message("a", attachment: attachment)], subscriptionID: sub.id, advancesSyncMarker: true)

        let message = try #require(try await store.message(id: id))
        #expect(message.isRead)
        #expect(message.attachment?.localPath == "Attachments/a.png")
    }

    @Test("The same ntfy id on two subscriptions is two messages")
    func uniquePerSubscription() async throws {
        let (store, first) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let second = try await store.addSubscription(topic: "other", serverID: server.id)

        try await store.upsert([Sample.message("same")], subscriptionID: first.id, advancesSyncMarker: true)
        try await store.upsert([Sample.message("same")], subscriptionID: second.id, advancesSyncMarker: true)

        #expect(try await store.messages(matching: MessageQuery()).count == 2)
    }

    @Test("Control, delete and clear events aren't stored")
    func skipsNonMessageEvents() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        let result = try await store.upsert(
            [
                Sample.message("o", event: .open),
                Sample.message("k", event: .keepalive),
                Sample.message("d", event: .messageDelete),
                Sample.message("c", event: .messageClear),
                Sample.message("u", event: .unknown("future")),
            ],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )

        #expect(result.inserted.isEmpty)
        #expect(try await store.messages(matching: MessageQuery()).isEmpty)
        #expect(try await store.lastMessageID(for: sub.id) == nil)
    }

    @Test("Upserting into a missing subscription throws")
    func upsertUnknownSubscription() async throws {
        let store = try makeTestStore()
        let missing = UUID()

        await #expect(throws: PersistenceError.subscriptionNotFound(missing)) {
            try await store.upsert([Sample.message("a")], subscriptionID: missing, advancesSyncMarker: true)
        }
    }

    @Test("Fields map from the wire format and back out")
    func fieldsRoundTrip() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let full = try Fixture.message("ntfy-message-full")

        try await store.upsert([full], subscriptionID: sub.id, advancesSyncMarker: true)

        let stored = try #require(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: full.id)))
        #expect(stored.sequenceID == full.effectiveSequenceID)
        #expect(stored.time == full.time)
        #expect(stored.title == full.title)
        #expect(stored.isMarkdown == full.isMarkdown)
        #expect(stored.priority == full.effectivePriority)
        #expect(stored.tags == full.tags)
        #expect(stored.click == full.click)
        #expect(stored.actions == full.actions)
        #expect(stored.attachment?.url == full.attachment?.url)
        #expect(stored.attachment?.name == full.attachment?.name)
        #expect(!stored.isRead)
    }

    @Test("A base64 body that's really UTF-8 is stored as text")
    func base64Body() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        var message = Sample.message("b64")
        message.message = Data("héllo".utf8).base64EncodedString()
        message.encoding = "base64"

        try await store.upsert([message], subscriptionID: sub.id, advancesSyncMarker: true)

        #expect(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: "b64"))?.body == "héllo")
    }

    // MARK: - since= marker

    @Test("lastMessageID follows the newest message received")
    func lastMessageIDAdvances() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        #expect(try await store.lastMessageID(for: sub.id) == nil)

        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)
        #expect(try await store.lastMessageID(for: sub.id) == "m2")

        // An older message arriving late doesn't move it backwards.
        try await store.upsert([Sample.message("old", at: TestDate.daysAgo(1))], subscriptionID: sub.id, advancesSyncMarker: true)
        #expect(try await store.lastMessageID(for: sub.id) == "m2")
    }

    @Test("Within one second, the last message the server sent is the marker")
    func lastMessageIDTiesGoToArrivalOrder() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        try await store.upsert(
            [Sample.message("first"), Sample.message("second")],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )

        #expect(try await store.lastMessageID(for: sub.id) == "second")
    }

    @Test("A single-message fetch doesn't move the marker past a gap")
    func extensionFetchLeavesMarker() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(2), subscriptionID: sub.id, advancesSyncMarker: true)

        // The extension fetched one pushed message. Earlier pushes may have been
        // dropped, so catch-up must still start from m1.
        let pushed = Sample.message("pushed", at: TestDate.reference.addingTimeInterval(3_600))
        try await store.upsert([pushed], subscriptionID: sub.id, advancesSyncMarker: false)

        #expect(try await store.lastMessageID(for: sub.id) == "m1")
        #expect(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: "pushed")) != nil)
    }

    @Test("A prune that empties a topic keeps its marker")
    func markerSurvivesPrune() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.markAllRead(in: .all, through: .distantFuture)

        try await store.prune(RetentionRules(messages: .oneDay), now: .distantFuture)

        #expect(try await store.messages(matching: MessageQuery()).isEmpty)
        #expect(try await store.lastMessageID(for: sub.id) == "m2")
    }

    // MARK: - Read state and unread counts

    @Test("Unread counts per subscription and in total")
    func unreadCounts() async throws {
        let (store, first) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let second = try await store.addSubscription(topic: "second", serverID: server.id)
        let empty = try await store.addSubscription(topic: "empty", serverID: server.id)
        try await store.setMuted(true, subscriptionID: second.id)

        try await store.upsert(Sample.messages(3), subscriptionID: first.id, advancesSyncMarker: true)
        try await store.upsert(Sample.messages(2), subscriptionID: second.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: first.id, ntfyID: "m0"), true)

        let counts = try await store.unreadCounts()
        #expect(counts.count(for: first.id) == 2)
        // Muted topics still count. The badge policy is #12's and #13's.
        #expect(counts.count(for: second.id) == 2)
        #expect(counts.bySubscription[empty.id] == nil)
        #expect(counts.total == 4)
    }

    @Test("Marking read and unread, with readAt set only on a transition")
    func markReadUnread() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(2), subscriptionID: sub.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "m0")

        try await store.setRead(id, true)
        let firstRead = try #require(try await store.message(id: id)?.readAt)
        try await Task.sleep(for: .milliseconds(10))
        try await store.setRead(id, true)
        #expect(try await store.message(id: id)?.readAt == firstRead)
        #expect(try await store.unreadCounts().total == 1)

        try await store.setRead(id, false)
        let unread = try #require(try await store.message(id: id))
        #expect(!unread.isRead)
        #expect(unread.readAt == nil)
        #expect(try await store.unreadCounts().total == 2)
    }

    @Test("Unread-only queries and limits")
    func unreadOnlyQuery() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(5), subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: sub.id, ntfyID: "m4"), true)

        let unread = try await store.messages(matching: MessageQuery(unreadOnly: true))
        #expect(unread.map(\.ntfyID) == ["m3", "m2", "m1", "m0"])
        let limited = try await store.messages(matching: MessageQuery(unreadOnly: true, limit: 2))
        #expect(limited.map(\.ntfyID) == ["m3", "m2"])
    }

    @Test("Mark all read in one topic leaves the others and moves its marker")
    func markAllReadInTopic() async throws {
        let (store, first) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let second = try await store.addSubscription(topic: "second", serverID: server.id)
        let messages = Sample.messages(3)
        try await store.upsert(messages, subscriptionID: first.id, advancesSyncMarker: true)
        try await store.upsert(Sample.messages(2), subscriptionID: second.id, advancesSyncMarker: true)

        try await store.markAllRead(in: .subscription(first.id), through: .distantFuture)

        let counts = try await store.unreadCounts()
        #expect(counts.count(for: first.id) == 0)
        #expect(counts.count(for: second.id) == 2)
        let marked = try #require(try await store.subscription(id: first.id))
        #expect(marked.lastReadMessageID == "m2")
        // The marker message's server time, not when the mark-all ran (#8).
        #expect(marked.lastReadAt == messages[2].time)
        #expect(try await store.subscription(id: second.id)?.lastReadMessageID == nil)
    }

    @Test("Mark all read globally covers every topic")
    func markAllReadGlobal() async throws {
        let (store, first) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let second = try await store.addSubscription(topic: "second", serverID: server.id)
        try await store.upsert(Sample.messages(3), subscriptionID: first.id, advancesSyncMarker: true)
        try await store.upsert(Sample.messages(2), subscriptionID: second.id, advancesSyncMarker: true)

        try await store.markAllRead(in: .all, through: .distantFuture)

        #expect(try await store.unreadCounts() == .zero)
        #expect(try await store.subscription(id: first.id)?.lastReadMessageID == "m2")
        #expect(try await store.subscription(id: second.id)?.lastReadMessageID == "m1")
    }

    @Test("Mark all read stops at the cutoff, so a message that arrived after stays unread")
    func markAllReadCutoff() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let messages = Sample.messages(3)
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)

        // The list showed m0 and m1. m2 arrived before the tap.
        try await store.markAllRead(in: .subscription(sub.id), through: messages[1].time)

        let unread = try await store.messages(matching: MessageQuery(unreadOnly: true))
        #expect(unread.map(\.ntfyID) == ["m2"])
        #expect(try await store.subscription(id: sub.id)?.lastReadMessageID == "m1")
    }

    @Test("Mark all read with nothing unread leaves the marker alone")
    func markAllReadNothingUnread() async throws {
        let (store, sub) = try await makeStoreWithSubscription()

        try await store.markAllRead(in: .all, through: .distantFuture)

        #expect(try await store.subscription(id: sub.id)?.lastReadAt == nil)
    }

    // MARK: - Pruning

    @Test("Prune deletes old read messages and keeps unread ones at any age")
    func pruneReadOnly() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(
            [
                Sample.message("old-read", at: TestDate.daysAgo(10)),
                Sample.message("old-unread", at: TestDate.daysAgo(10)),
                Sample.message("new-read", at: TestDate.daysAgo(1)),
            ],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )
        try await store.setRead(
            [MessageID(subscriptionID: sub.id, ntfyID: "old-read"), MessageID(subscriptionID: sub.id, ntfyID: "new-read")],
            true
        )

        let removed = try await store.prune(RetentionRules(messages: .oneWeek), now: TestDate.reference)

        #expect(removed.messageCount == 1)
        let left = try await store.messages(matching: MessageQuery()).map(\.ntfyID)
        #expect(Set(left) == ["old-unread", "new-read"])
    }

    @Test("A subscription's retention override replaces the app-wide cutoff")
    func pruneOverride() async throws {
        let (store, keepLonger) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let keepShorter = try await store.addSubscription(topic: "short", serverID: server.id)
        try await store.setRetentionOverride(.oneMonth, subscriptionID: keepLonger.id)
        try await store.setRetentionOverride(.oneDay, subscriptionID: keepShorter.id)
        for sub in [keepLonger, keepShorter] {
            try await store.upsert([Sample.message("ten-days", at: TestDate.daysAgo(10))], subscriptionID: sub.id, advancesSyncMarker: true)
        }
        try await store.markAllRead(in: .all, through: .distantFuture)

        try await store.prune(RetentionRules(messages: .oneWeek), now: TestDate.reference)

        #expect(try await store.messages(matching: MessageQuery(scope: .subscription(keepLonger.id))).count == 1)
        #expect(try await store.messages(matching: MessageQuery(scope: .subscription(keepShorter.id))).isEmpty)
    }

    @Test("Prune reports the attachment files it orphaned")
    func pruneReportsAttachments() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let attachment = NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png")
        try await store.upsert(
            [
                Sample.message("with-file", at: TestDate.daysAgo(10), attachment: attachment),
                Sample.message("no-file", at: TestDate.daysAgo(10)),
            ],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )
        try await store.setAttachmentLocalPath("Attachments/a.png", id: MessageID(subscriptionID: sub.id, ntfyID: "with-file"))
        try await store.markAllRead(in: .all, through: .distantFuture)

        let removed = try await store.prune(RetentionRules(messages: .oneWeek), now: TestDate.reference)

        #expect(removed == RemovalResult(messageCount: 2, attachmentLocalPaths: ["Attachments/a.png"]))
    }
}
