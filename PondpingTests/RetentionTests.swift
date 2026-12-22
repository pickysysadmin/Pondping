//
//  RetentionTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Retention and auto-prune (#11), all against `TestDate.reference` as "now"
/// so nothing depends on the wall clock.
@Suite("Retention")
struct RetentionTests {

    // MARK: - Rules

    @Test("Never has no cutoff, and every duration counts back from now")
    func cutoffs() {
        let now = TestDate.reference
        #expect(MessageRetention.never.cutoff(from: now) == nil)
        #expect(MessageRetention.oneDay.cutoff(from: now) == TestDate.daysAgo(1))
        #expect(MessageRetention.oneWeek.cutoff(from: now) == TestDate.daysAgo(7))
        #expect(MessageRetention.oneYear.cutoff(from: now) == TestDate.daysAgo(365))
        #expect(AttachmentRetention.sameAsMessages.days == nil)
        #expect(RetentionRules(attachments: .oneWeek).attachmentCutoff(now: now) == TestDate.daysAgo(7))
    }

    @Test("A stored day count maps to the nearest case, ties and negatives going longer")
    func storedDays() {
        #expect(MessageRetention(storedDays: -1) == .never)
        #expect(MessageRetention(storedDays: -3) == .never)
        #expect(MessageRetention(storedDays: 0) == .oneDay)
        #expect(MessageRetention(storedDays: 4) == .oneWeek)
        #expect(MessageRetention(storedDays: 30) == .oneMonth)
        #expect(MessageRetention(storedDays: 5_000) == .oneYear)
    }

    @Test("A topic's override replaces the app-wide setting, Never included")
    func overrideCutoff() {
        let rules = RetentionRules(messages: .oneWeek)
        let now = TestDate.reference
        #expect(rules.messageCutoff(overrideDays: nil, now: now) == TestDate.daysAgo(7))
        #expect(rules.messageCutoff(overrideDays: 30, now: now) == TestDate.daysAgo(30))
        #expect(rules.messageCutoff(overrideDays: -1, now: now) == nil)
        #expect(RetentionRules().messageCutoff(overrideDays: 1, now: now) == TestDate.daysAgo(1))
    }

    @Test("An attachment ages out only when it's read, unless Keep Unread is off")
    func attachmentAgesOut() {
        let now = TestDate.reference
        let old = TestDate.daysAgo(10)
        let rules = RetentionRules(attachments: .oneWeek)
        #expect(rules.attachmentHasAgedOut(messageTime: old, isRead: true, now: now))
        #expect(!rules.attachmentHasAgedOut(messageTime: old, isRead: false, now: now))
        #expect(!rules.attachmentHasAgedOut(messageTime: TestDate.daysAgo(1), isRead: true, now: now))
        #expect(RetentionRules(attachments: .oneWeek, keepsUnread: false)
            .attachmentHasAgedOut(messageTime: old, isRead: false, now: now))
        #expect(!RetentionRules().attachmentHasAgedOut(messageTime: .distantPast, isRead: true, now: now))
    }

    // MARK: - The store, with an injected clock

    /// One topic holding a read and an unread message at each of these ages,
    /// in days, ids `r<age>` and `u<age>`.
    private func seed(ages: [Double] = [0.5, 3, 10, 40, 400]) async throws -> (SwiftDataStore, SubscriptionSnapshot) {
        let (store, sub) = try await makeStoreWithSubscription()
        var messages: [NtfyMessage] = []
        for age in ages {
            messages.append(Sample.message("r\(age)", at: TestDate.daysAgo(age)))
            messages.append(Sample.message("u\(age)", at: TestDate.daysAgo(age)))
        }
        try await store.upsert(messages, subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setRead(ages.map { MessageID(subscriptionID: sub.id, ntfyID: "r\($0)") }, true)
        return (store, sub)
    }

    private func ids(_ store: SwiftDataStore) async throws -> Set<String> {
        Set(try await store.messages(matching: MessageQuery()).map(\.ntfyID))
    }

    @Test("Never deletes nothing")
    func neverPrunes() async throws {
        let (store, _) = try await seed()
        let removed = try await store.prune(RetentionRules(messages: .never, keepsUnread: false), now: TestDate.reference)
        #expect(removed == RemovalResult())
        #expect(try await ids(store).count == 10)
    }

    @Test("A week deletes read messages older than a week and keeps unread ones")
    func weekKeepsUnread() async throws {
        let (store, _) = try await seed()
        let removed = try await store.prune(RetentionRules(messages: .oneWeek), now: TestDate.reference)
        #expect(removed.messageCount == 3)
        #expect(try await ids(store) == ["r0.5", "r3.0", "u0.5", "u3.0", "u10.0", "u40.0", "u400.0"])
    }

    @Test("With Keep Unread off, unread messages age out too")
    func weekDeletesUnread() async throws {
        let (store, _) = try await seed()
        try await store.prune(RetentionRules(messages: .oneWeek, keepsUnread: false), now: TestDate.reference)
        #expect(try await ids(store) == ["r0.5", "r3.0", "u0.5", "u3.0"])
    }

    @Test("Moving the clock forward prunes what has since aged out")
    func clockMoves() async throws {
        let (store, _) = try await seed()
        let rules = RetentionRules(messages: .oneMonth, keepsUnread: false)
        try await store.prune(rules, now: TestDate.reference)
        #expect(try await ids(store).count == 6)

        try await store.prune(rules, now: TestDate.reference.addingTimeInterval(28 * 86_400))
        #expect(try await ids(store) == ["r0.5", "u0.5"])
    }

    @Test("A topic set to Never keeps everything while others prune")
    func overrideNever() async throws {
        let (store, kept) = try await seed()
        let server = try #require(try await store.servers().first)
        let other = try await store.addSubscription(topic: "other", serverID: server.id)
        try await store.upsert([Sample.message("old", at: TestDate.daysAgo(10))], subscriptionID: other.id, advancesSyncMarker: true)
        try await store.setRetentionOverride(.never, subscriptionID: kept.id)

        try await store.prune(RetentionRules(messages: .oneDay, keepsUnread: false), now: TestDate.reference)

        #expect(try await store.messages(matching: MessageQuery(scope: .subscription(kept.id))).count == 10)
        #expect(try await store.messages(matching: MessageQuery(scope: .subscription(other.id))).isEmpty)
    }

    @Test("A boundary message survives: older than, not at")
    func boundary() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert([Sample.message("edge", at: TestDate.daysAgo(7))], subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.prune(RetentionRules(messages: .oneWeek, keepsUnread: false), now: TestDate.reference)
        #expect(try await ids(store) == ["edge"])
    }

    // MARK: Attachments

    private func attachment(_ name: String) -> NtfyAttachment {
        NtfyAttachment(name: name, url: "https://ntfy.example.com/file/\(name)")
    }

    @Test("A message's file goes with it")
    func fileGoesWithMessage() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert([Sample.message("old", at: TestDate.daysAgo(10), attachment: attachment("a.png"))], subscriptionID: sub.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "old")
        try await store.setAttachmentLocalPath("Attachments/x/old/a.png", id: id)
        try await store.setRead(id, true)

        let removed = try await store.prune(RetentionRules(messages: .oneWeek), now: TestDate.reference)

        #expect(removed == RemovalResult(messageCount: 1, attachmentLocalPaths: ["Attachments/x/old/a.png"]))
    }

    @Test("A shorter attachment setting removes files early and keeps the messages")
    func attachmentsEarlier() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.upsert(
            [
                Sample.message("read-old", at: TestDate.daysAgo(3), attachment: attachment("a.png")),
                Sample.message("unread-old", at: TestDate.daysAgo(3), attachment: attachment("b.png")),
                Sample.message("read-new", at: TestDate.daysAgo(0.5), attachment: attachment("c.png")),
            ],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )
        for name in ["read-old", "unread-old", "read-new"] {
            try await store.setAttachmentLocalPath("Attachments/x/\(name)/f", id: MessageID(subscriptionID: sub.id, ntfyID: name))
        }
        try await store.setRead(
            [MessageID(subscriptionID: sub.id, ntfyID: "read-old"), MessageID(subscriptionID: sub.id, ntfyID: "read-new")],
            true
        )

        let removed = try await store.prune(RetentionRules(messages: .never, attachments: .oneDay), now: TestDate.reference)

        #expect(removed == RemovalResult(messageCount: 0, attachmentLocalPaths: ["Attachments/x/read-old/f"]))
        #expect(try await ids(store).count == 3)
        let readOld = try #require(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: "read-old")))
        #expect(readOld.attachment?.localPath == nil)
        #expect(readOld.attachment?.url != nil)
        let unread = try #require(try await store.message(id: MessageID(subscriptionID: sub.id, ntfyID: "unread-old")))
        #expect(unread.attachment?.localPath != nil)
    }

    @Test("A topic kept forever still sheds files on the attachment schedule")
    func attachmentsIgnoreNeverOverride() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        try await store.setRetentionOverride(.never, subscriptionID: sub.id)
        try await store.upsert([Sample.message("old", at: TestDate.daysAgo(10), attachment: attachment("a.png"))], subscriptionID: sub.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "old")
        try await store.setAttachmentLocalPath("Attachments/x/old/a.png", id: id)
        try await store.setRead(id, true)

        let removed = try await store.prune(RetentionRules(messages: .oneDay, attachments: .oneWeek), now: TestDate.reference)

        #expect(removed == RemovalResult(messageCount: 0, attachmentLocalPaths: ["Attachments/x/old/a.png"]))
    }

    // MARK: Delete all read, and counts

    @Test("Delete All Read removes every read message at any age and keeps unread ones")
    func deleteAllRead() async throws {
        let (store, sub) = try await seed()
        try await store.setRetentionOverride(.never, subscriptionID: sub.id)

        let removed = try await store.deleteAllRead()

        #expect(removed.messageCount == 5)
        #expect(try await ids(store).allSatisfy { $0.hasPrefix("u") })
        #expect(try await store.messageCounts() == [sub.id: 5])
    }

    @Test("Message counts list every topic, empty ones as zero")
    func messageCounts() async throws {
        let (store, sub) = try await seed()
        let server = try #require(try await store.servers().first)
        let empty = try await store.addSubscription(topic: "empty", serverID: server.id)
        #expect(try await store.messageCounts() == [sub.id: 10, empty.id: 0])
    }
}

// MARK: - The pruner

@MainActor
@Suite("Retention pruner")
struct RetentionPrunerTests {

    @MainActor final class Box {
        var now = TestDate.reference
        var rules = RetentionRules(messages: .oneWeek, keepsUnread: false)
        var removed: [RemovalResult] = []
        var reloads = 0
    }

    let box = Box()

    private func makePruner(_ store: SwiftDataStore) -> RetentionPruner {
        let box = box
        return RetentionPruner(
            messages: store,
            rules: { box.rules },
            now: { box.now },
            didRemove: { box.removed.append($0) },
            didChangeStore: { box.reloads += 1 }
        )
    }

    @Test("Prunes at once, then at most hourly until a rule changes")
    func throttle() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let pruner = makePruner(store)
        try await store.upsert([Sample.message("old", at: TestDate.daysAgo(10))], subscriptionID: sub.id, advancesSyncMarker: true)

        #expect(await pruner.pruneIfDue().messageCount == 1)
        #expect(box.reloads == 1)

        // Ages out ten minutes later, but the hour isn't up.
        try await store.upsert([Sample.message("edge", at: TestDate.daysAgo(7))], subscriptionID: sub.id, advancesSyncMarker: true)
        box.now = TestDate.reference.addingTimeInterval(600)
        #expect(await pruner.pruneIfDue().messageCount == 0)

        // A changed rule makes the next one run regardless.
        pruner.rulesDidChange()
        #expect(await pruner.pruneIfDue().messageCount == 1)

        box.now = TestDate.reference.addingTimeInterval(600 + RetentionPruner.minimumInterval)
        #expect(pruner.lastPrunedAt != nil)
        #expect(await pruner.pruneIfDue() == RemovalResult())
        #expect(box.reloads == 2)
    }

    @Test("Every removal is handed on for its files, and an empty one doesn't reload")
    func handsOnRemovals() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let pruner = makePruner(store)
        try await store.upsert(
            [Sample.message("old", at: TestDate.daysAgo(10), attachment: NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png"))],
            subscriptionID: sub.id,
            advancesSyncMarker: true
        )
        try await store.setAttachmentLocalPath("Attachments/x/old/a.png", id: MessageID(subscriptionID: sub.id, ntfyID: "old"))

        await pruner.prune()
        await pruner.prune()

        #expect(box.removed == [
            RemovalResult(messageCount: 1, attachmentLocalPaths: ["Attachments/x/old/a.png"]),
            RemovalResult(),
        ])
        #expect(box.reloads == 1)
    }

    @Test("Delete All Read goes through the same hand-off")
    func deleteAllRead() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let pruner = makePruner(store)
        try await store.upsert(Sample.messages(3), subscriptionID: sub.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: sub.id, ntfyID: "m1"), true)

        #expect(await pruner.deleteAllRead().messageCount == 1)
        #expect(box.removed.map(\.messageCount) == [1])
        #expect(box.reloads == 1)
    }
}

// MARK: - Attachments that aged out

@MainActor
@Suite("Retention and the download queue")
struct RetentionDownloadTests {

    @MainActor final class Box {
        var now = TestDate.reference
        var rules = RetentionRules(attachments: .oneDay)
    }

    @Test("A file the attachment setting removed isn't downloaded again until tapped")
    func notRequeued() async throws {
        let (store, sub) = try await makeStoreWithSubscription()
        let server = try #require(try await store.servers().first)
        let files = AttachmentFiles(root: FileManager.default.temporaryDirectory
            .appending(path: "PondpingRetention-\(UUID().uuidString)", directoryHint: .isDirectory))
        defer { try? FileManager.default.removeItem(at: files.root) }
        let fetcher = FakeAttachmentFetcher()
        let box = Box()
        let downloader = AttachmentDownloader(
            messages: store,
            subscriptions: store,
            credentials: EphemeralCredentialStore(),
            files: files,
            fetcher: fetcher,
            preferences: { AttachmentPreferences() },
            retention: { box.rules },
            now: { box.now }
        )
        let pruner = RetentionPruner(
            messages: store,
            rules: { box.rules },
            now: { box.now },
            didRemove: { downloader.removeFiles($0) }
        )

        // Arrives now, with a server copy that lasts a week.
        let attachment = NtfyAttachment(
            name: "a.png",
            type: "image/png",
            size: 100,
            expires: TestDate.reference.addingTimeInterval(7 * 86_400),
            url: "https://ntfy.example.com/file/a.png"
        )
        try await store.upsert([Sample.message("a1", attachment: attachment)], subscriptionID: sub.id, advancesSyncMarker: true)
        let id = MessageID(subscriptionID: sub.id, ntfyID: "a1")
        try await store.setRead(id, true)
        await downloader.downloadPending()
        let path = try #require(try await store.message(id: id)?.attachment?.localPath)
        #expect(files.existingFile(for: path) != nil)

        // Two days on, the prune removes the file and keeps the message.
        box.now = TestDate.reference.addingTimeInterval(2 * 86_400)
        await pruner.prune()
        await downloader.finishRemovals()
        #expect(files.existingFile(for: path) == nil)
        let pruned = try #require(try await store.message(id: id))
        #expect(pruned.attachment?.localPath == nil)

        // The next sweep leaves it alone, and the detail says why.
        await downloader.downloadPending()
        #expect(fetcher.requests.count == 1)
        let state = downloader.state(for: pruned, server: server)
        #expect(state == .available(.agedOut))
        #expect(AttachmentSection.downloadTitle(for: state) == "Download")

        // A tap still fetches it.
        await downloader.download(id)
        #expect(fetcher.requests.count == 2)

        // Once the server's copy expires too, there's nothing to offer, and
        // it doesn't claim the file was never downloaded.
        await pruner.prune()
        box.now = TestDate.reference.addingTimeInterval(8 * 86_400)
        let gone = try #require(try await store.message(id: id))
        let removed = downloader.state(for: gone, server: server)
        #expect(removed == .removed)
        #expect(AttachmentSection.downloadTitle(for: removed) == nil)
    }
}

// MARK: - Settings

@MainActor
@Suite("Retention settings")
struct RetentionSettingsTests {

    @Test("Defaults: Never, same as messages, keep unread")
    func defaults() {
        let settings = AppSettings(storage: InMemorySettingsStore())
        #expect(settings.retentionRules == RetentionRules(messages: .never, attachments: .sameAsMessages, keepsUnread: true))
    }

    @Test("Retention survives a relaunch, and an unknown value falls back")
    func roundTrip() {
        let storage = InMemorySettingsStore()
        let first = AppSettings(storage: storage)
        first.messageRetention = .threeMonths
        first.attachmentRetention = .oneWeek
        first.keepsUnread = false

        let second = AppSettings(storage: storage)
        #expect(second.retentionRules == RetentionRules(messages: .threeMonths, attachments: .oneWeek, keepsUnread: false))

        let odd = AppSettings(storage: InMemorySettingsStore(strings: [
            AppSettings.Key.messageRetention: "12",
            AppSettings.Key.attachmentRetention: "fortnight",
        ]))
        #expect(odd.messageRetention == .oneWeek)
        #expect(odd.attachmentRetention == .sameAsMessages)
    }
}
