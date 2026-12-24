//
//  StorageCapTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The total storage caps (#71): the room automatic attachment downloads have
/// on disk, in the app's sweep and in the extension, and the most each stored
/// message keeps. Each test is named after the audit finding it pins.
@MainActor
@Suite("Storage caps")
struct StorageCapTests {

    let store: SwiftDataStore
    let credentials = EphemeralCredentialStore()
    let fetcher = FakeAttachmentFetcher()
    let files: AttachmentFiles
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        let address = try NtfyServerURL("https://ntfy.example.com")
        server = try await store.addServer(address, authKind: .none, usesRelay: true)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PondpingStorageCap-\(UUID().uuidString)", directoryHint: .isDirectory)
        files = AttachmentFiles(root: root)
    }

    private let now = TestDate.reference

    private func attachment(_ name: String = "a.png", size: Int64? = 3_000) -> NtfyAttachment {
        NtfyAttachment(
            name: name,
            type: "image/png",
            size: size,
            expires: TestDate.reference.addingTimeInterval(3 * 3_600),
            url: "https://ntfy.example.com/file/\(name)"
        )
    }

    private func snapshot(_ name: String = "a.png", size: Int64? = 3_000) -> AttachmentSnapshot {
        AttachmentSnapshot(name: name, type: "image/png", size: size,
                           expires: now.addingTimeInterval(3_600),
                           url: "https://ntfy.example.com/file/\(name)", localPath: nil)
    }

    /// Storage with `room` bytes left under the total limit and plenty free.
    private func underTotal(room: Int64) -> AttachmentStorage {
        AttachmentStorage(usedBytes: AttachmentStorage.totalLimit - room, availableBytes: 100_000_000_000)
    }

    /// Storage far under the total, with `room` bytes left above the floor.
    private func aboveFloor(room: Int64) -> AttachmentStorage {
        AttachmentStorage(usedBytes: 0, availableBytes: AttachmentStorage.freeSpaceFloor + room)
    }

    private func decide(
        _ attachment: AttachmentSnapshot,
        storage: AttachmentStorage,
        limit: AttachmentSizeLimit = .mb15,
        isUserInitiated: Bool = false
    ) -> AttachmentDecision {
        AttachmentPolicy.decide(
            attachment, hasLocalCopy: false, origin: .server,
            preferences: AttachmentPreferences(policy: .always, sizeLimit: limit),
            topic: subscription.id, storage: storage, now: now, isUserInitiated: isUserInitiated
        )
    }

    @discardableResult
    private func receive(_ id: String, _ attachment: NtfyAttachment) async throws -> MessageID {
        try await store.upsert([Sample.message(id, attachment: attachment)], subscriptionID: subscription.id, advancesSyncMarker: true)
        return MessageID(subscriptionID: subscription.id, ntfyID: id)
    }

    // MARK: - F-2ac0667fd0 / F-e13b5fe0b1: the app's automatic downloads

    // THREAT-MODEL I16a
    @Test("F-2ac0667fd0: a full attachments folder stops automatic downloads; a tap still downloads")
    func f_2ac0667fd0_totalLimit() {
        let full = AttachmentStorage(usedBytes: AttachmentStorage.totalLimit, availableBytes: 100_000_000_000)
        #expect(decide(snapshot(), storage: full) == .skip(.storageLimitReached))
        #expect(decide(snapshot(size: nil), storage: full) == .skip(.storageLimitReached),
                "no declared size still needs a byte")
        // Over the total by a lot, as a flood measured late can be.
        let over = AttachmentStorage(usedBytes: .max, availableBytes: nil)
        #expect(decide(snapshot(), storage: over) == .skip(.storageLimitReached))

        #expect(decide(snapshot(size: 3_000), storage: full, isUserInitiated: true)
                == .download(allowsExpensiveNetwork: true, maxBytes: AttachmentPolicy.tapLimit(declaredSize: 3_000)))
    }

    // THREAT-MODEL I16a
    @Test("F-e13b5fe0b1: a file that doesn't fit is skipped, and the cap is lowered to the room left")
    func f_e13b5fe0b1_roomLeft() {
        #expect(decide(snapshot(size: 3_001), storage: underTotal(room: 3_000)) == .skip(.storageLimitReached))
        #expect(decide(snapshot(size: 3_000), storage: underTotal(room: 3_000))
                == .download(allowsExpensiveNetwork: true, maxBytes: 3_000))
        // No size, or a lying one: the fetcher stops at the room left.
        #expect(decide(snapshot(size: nil), storage: underTotal(room: 3_000))
                == .download(allowsExpensiveNetwork: true, maxBytes: 3_000))
        // Plenty of room: the reader's own limit.
        #expect(decide(snapshot(), storage: .unlimited) == .download(allowsExpensiveNetwork: true, maxBytes: 15_000_000))
        // The reader's limit is the reason when both apply.
        #expect(decide(snapshot(size: 20_000_000), storage: underTotal(room: 0)) == .skip(.overSizeLimit))
    }

    // THREAT-MODEL I16a
    @Test("F-e13b5fe0b1: a device near its free-space floor gets no automatic downloads")
    func f_e13b5fe0b1_freeSpaceFloor() {
        #expect(decide(snapshot(size: 3_001), storage: aboveFloor(room: 3_000)) == .skip(.lowOnSpace))
        #expect(decide(snapshot(), storage: aboveFloor(room: -5_000)) == .skip(.lowOnSpace))
        #expect(decide(snapshot(size: nil), storage: aboveFloor(room: 3_000))
                == .download(allowsExpensiveNetwork: true, maxBytes: 3_000))
        // Unknown free space leaves the total as the only check.
        #expect(decide(snapshot(), storage: AttachmentStorage(usedBytes: 0, availableBytes: nil))
                == .download(allowsExpensiveNetwork: true, maxBytes: 15_000_000))
        // The total is named first when both are short.
        let both = AttachmentStorage(usedBytes: AttachmentStorage.totalLimit, availableBytes: 0)
        #expect(decide(snapshot(), storage: both) == .skip(.storageLimitReached))
        #expect(decide(snapshot(), storage: both, isUserInitiated: true) != .skip(.lowOnSpace))
    }

    // THREAT-MODEL I16a
    @Test("F-2ac0667fd0: the sweep counts each kept file against the room it measured, and stops")
    func f_2ac0667fd0_sweepStops() async throws {
        // Room for one 3,000-byte file (it takes at least 3,000 on disk),
        // not two.
        let room = AttachmentStorage(usedBytes: AttachmentStorage.totalLimit - 5_000, availableBytes: 100_000_000_000)
        fetcher.respond { _ in Data(count: 3_000) }
        let downloader = AttachmentDownloader(
            messages: store, subscriptions: store, credentials: credentials, files: files, fetcher: fetcher,
            preferences: { AttachmentPreferences() }, now: { TestDate.reference },
            measureStorage: { room }
        )
        let older = try await receive("m1", attachment("one.png"))
        try await store.upsert(
            [Sample.message("m2", at: TestDate.reference.addingTimeInterval(60), attachment: attachment("two.png"))],
            subscriptionID: subscription.id, advancesSyncMarker: true
        )
        let newer = MessageID(subscriptionID: subscription.id, ntfyID: "m2")

        await downloader.downloadPending()

        #expect(fetcher.requests.count == 1, "the second file no longer fits")
        #expect(fetcher.requests.first?.maxBytes == 5_000)
        let kept = try #require(try await store.message(id: newer))
        #expect(kept.attachment?.localPath != nil, "newest first")
        let waiting = try #require(try await store.message(id: older))
        #expect(waiting.attachment?.localPath == nil)
        #expect(downloader.state(for: waiting, server: server) == .available(.storageLimitReached))
        #expect(AttachmentSection.statusText(
            for: .available(.storageLimitReached), attachment: try #require(waiting.attachment), origin: .server, now: now
        ).contains("5 GB"))

        // The reader taps it: the limit doesn't stop a tap.
        await downloader.download(older)
        #expect(fetcher.requests.count == 2)
        #expect(try await store.message(id: older)?.attachment?.localPath != nil)
    }

    @Test("F-2ac0667fd0: the folder is measured on disk, and the volume's space read")
    func f_2ac0667fd0_measures() async throws {
        let empty = await files.measureStorage()
        #expect(empty.usedBytes == 0)
        #expect(empty.availableBytes.map { $0 > 0 } == true)

        let source = FileManager.default.temporaryDirectory.appending(path: "cap-\(UUID().uuidString)")
        try Data(count: 10_000).write(to: source)
        let path = AttachmentFiles.relativePath(for: MessageID(subscriptionID: subscription.id, ntfyID: "m1"),
                                                name: "a.bin", type: nil)
        try files.install(source, at: path)
        #expect(await files.measureStorage().usedBytes >= 10_000)
    }

    @Test("F-2ac0667fd0: room is counted down as files land, without overflowing")
    func f_2ac0667fd0_adding() {
        let start = AttachmentStorage(usedBytes: 1_000, availableBytes: 5_000)
        #expect(start.adding(500, topic: subscription.id)
                == AttachmentStorage(usedBytes: 1_500, availableBytes: 4_500, usedByTopic: [subscription.id: 500]))
        #expect(start.adding(-10, topic: subscription.id).usedBytes == 1_000)
        #expect(AttachmentStorage(usedBytes: .max - 1, availableBytes: nil).adding(10, topic: subscription.id).usedBytes == .max)
    }

    // MARK: - X-ce32bced31: the extension's downloads

    // THREAT-MODEL I16a
    @Test("X-ce32bced31: the extension checks the same room before it fetches")
    func x_ce32bced31_extension() async throws {
        let full = AttachmentStorage(usedBytes: AttachmentStorage.totalLimit, availableBytes: 100_000_000_000)
        let low = AttachmentStorage(usedBytes: 0, availableBytes: AttachmentStorage.freeSpaceFloor)
        for (index, storage) in [full, low].enumerated() {
            try await receive("p\(index)", attachment("p\(index).png"))
            let message = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "p\(index)")))
            let loader = PushAttachmentLoader(files: files, fetcher: fetcher, credentials: credentials, messages: store,
                                              preferences: AttachmentPreferences(), retention: RetentionRules(), measureStorage: { storage })
            #expect(await loader.load(message, server: server, isRepeatedPush: false, now: now) == nil)
        }
        #expect(fetcher.requests.isEmpty)

        // With a little room, the cap is the room, under the extension's 5 MB.
        try await receive("p9", attachment("p9.png", size: nil))
        let message = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "p9")))
        let some = aboveFloor(room: 7_000)
        let loader = PushAttachmentLoader(files: files, fetcher: fetcher, credentials: credentials, messages: store,
                                          preferences: AttachmentPreferences(), retention: RetentionRules(), measureStorage: { some })
        #expect(await loader.load(message, server: server, isRepeatedPush: false, now: now) != nil)
        #expect(fetcher.requests.map(\.maxBytes) == [7_000])
    }

    @Test("X-ce32bced31: the extension's decision takes the room, and only measures for a file it would fetch")
    func x_ce32bced31_decide() async throws {
        #expect(PushAttachmentLoader.decide(snapshot(), origin: .server, preferences: AttachmentPreferences(),
                                            topic: subscription.id, storage: underTotal(room: 0), now: now, isAgedOut: false) == .skip(.storageLimitReached))

        let counter = Counter()
        let external = NtfyAttachment(name: "x.png", type: "image/png", size: 10,
                                      expires: nil, url: "https://files.elsewhere.example/x.png")
        try await receive("ext", external)
        let message = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "ext")))
        let loader = PushAttachmentLoader(files: files, fetcher: fetcher, credentials: credentials, messages: store,
                                          preferences: AttachmentPreferences(), retention: RetentionRules(),
                                          measureStorage: { counter.bump(); return .unlimited })
        #expect(await loader.load(message, server: server, isRepeatedPush: false, now: now) == nil)
        #expect(counter.value == 0, "no walk of the folder for a file that waits for a tap anyway")
    }

    nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func bump() { lock.withLock { count += 1 } }
    }

    // MARK: - X-6b9b13fe65: stored message bytes

    // THREAT-MODEL G3
    @Test("X-6b9b13fe65: a 1 MiB message is stored within the field caps")
    func x_6b9b13fe65_capsFields() async throws {
        let huge = String(repeating: "a", count: 1_000_000)
        let url = "https://ntfy.example.com/" + huge
        let message = NtfyMessage(
            id: "big1", time: now, topic: "alerts",
            title: huge, message: huge,
            tags: Array(repeating: huge, count: 5) + (0..<100).map { "t\($0)" },
            click: url, icon: url,
            actions: (0..<1_000).map { _ in NtfyAction(kind: .http, label: "go", url: "https://ntfy.example.com/x", body: huge) }
                + [NtfyAction(kind: .view, label: "open", url: "https://ntfy.example.com/")],
            attachment: NtfyAttachment(name: huge, type: huge, size: 10, url: "https://ntfy.example.com/file/a.png")
        )
        try await store.upsert([message], subscriptionID: subscription.id, advancesSyncMarker: true)
        let stored = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "big1")))

        #expect(stored.body.utf8.count <= StoredMessageLimits.bodyBytes)
        #expect(stored.body.hasSuffix(StoredMessageLimits.bodyCutNotice))
        #expect(stored.title.map { $0.utf8.count <= StoredMessageLimits.titleBytes } == true)
        #expect(stored.tags.count == StoredMessageLimits.maxTags)
        #expect(stored.tags.allSatisfy { $0.utf8.count <= StoredMessageLimits.tagBytes })
        #expect(stored.click == nil && stored.icon == nil, "a URL is dropped, not cut")
        #expect(stored.actions.isEmpty, "the first few huge actions don't fit, and the rest aren't looked at")
        #expect(stored.attachment?.name.text.utf8.count ?? .max <= StoredMessageLimits.nameBytes)
        #expect(stored.attachment?.type == nil)

        // An attachment URL past the cap is dropped with its attachment.
        let longURL = NtfyMessage(id: "big2", time: now, topic: "alerts", message: "x",
                                  attachment: NtfyAttachment(name: "a", url: url))
        try await store.upsert([longURL], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "big2"))?.attachment == nil)
    }

    // THREAT-MODEL G3
    @Test("X-6b9b13fe65: an id longer than 64 bytes isn't stored at all")
    func x_6b9b13fe65_ids() async throws {
        let longID = String(repeating: "a", count: 65)
        let messages = [
            Sample.message(longID),
            NtfyMessage(id: "ok1", sequenceID: String(repeating: "s", count: 1_000), time: now, topic: "alerts"),
            Sample.message(""),
            Sample.message("good_id-1"),
            Sample.message(String(repeating: "b", count: 64)),
        ]
        let result = try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(result.inserted.map(\.ntfyID) == ["good_id-1", String(repeating: "b", count: 64)])
    }

    @Test("X-6b9b13fe65: ordinary messages are stored unchanged")
    func x_6b9b13fe65_ordinary() async throws {
        let body = String(repeating: "Backup finished. ", count: 240) // about 4 KB, ntfy's default limit
        let message = NtfyMessage(
            id: "ok2", time: now, topic: "alerts", title: "Backups 🎉", message: body,
            tags: ["white_check_mark", "backup"], click: "https://example.com/report",
            actions: [NtfyAction(kind: .view, label: "Open", url: "https://example.com/")]
        )
        try await store.upsert([message], subscriptionID: subscription.id, advancesSyncMarker: true)
        let stored = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "ok2")))
        #expect(stored.body == body)
        #expect(stored.title == "Backups 🎉")
        #expect(stored.tags == ["white_check_mark", "backup"])
        #expect(stored.click == "https://example.com/report")
        #expect(stored.actions == message.actions)
    }

    @Test("X-6b9b13fe65: text is cut at a whole character")
    func x_6b9b13fe65_characters() {
        // "👍🏽" is 8 bytes of UTF-8 in one character.
        let text = "ab" + String(repeating: "👍🏽", count: 3)
        #expect(StoredMessageLimits.truncated(text, maxBytes: 9) == "ab")
        #expect(StoredMessageLimits.truncated(text, maxBytes: 10) == "ab👍🏽")
        #expect(StoredMessageLimits.truncated(text, maxBytes: 100) == text)
        let body = String(repeating: "é", count: StoredMessageLimits.bodyBytes)
        let stored = StoredMessageLimits.storedBody(body)
        #expect(stored.utf8.count <= StoredMessageLimits.bodyBytes)
        #expect(stored.hasPrefix("ééé"))
    }
}
