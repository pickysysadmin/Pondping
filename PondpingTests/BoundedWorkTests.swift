//
//  BoundedWorkTests.swift
//  PondpingTests
//

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pondping

/// Large or crafted responses cost bounded work, off the main actor and in
/// slices (#105). Named after the fourth security audit's findings. See
/// `docs/notes/66-bounded-work.md`.
@MainActor
@Suite("Bounded work")
struct BoundedWorkTests {

    nonisolated private static let server = try! NtfyServerURL("https://ntfy.example.com")

    nonisolated private static func line(_ id: String, extra: String = "") -> String {
        #"{"id":"\#(id)","time":1700000000,"event":"message","topic":"alerts"\#(extra)}"#
    }

    nonisolated private static func body(_ lines: [String]) -> Data {
        Data(lines.joined(separator: "\n").utf8 + [0x0A])
    }

    /// How often the main actor got a turn while `work` ran. Work that holds
    /// it leaves one or two.
    private func mainActorTurns(during work: @escaping @MainActor () async throws -> Void) async throws -> Int {
        var isDone = false
        let task = Task {
            defer { isDone = true }
            try await work()
        }
        var turns = 0
        while !isDone {
            await Task.yield()
            turns += 1
        }
        try await task.value
        return turns
    }

    // MARK: - Decoding

    // THREAT-MODEL I6g
    @Test("F-3feba2da4d: a poll stops at its line limit, bad lines counted, and says it was cut")
    func F_3feba2da4d_lineLimit() async throws {
        let lines = ["{}", Self.line("a"), "", Self.line("b"), Self.line("c")]
        let cut = try await NtfyClient.decodePoll(Self.body(lines), isTruncated: false, maxLines: 4)
        #expect(cut.messages.map(\.id) == ["a", "b"])
        #expect(cut.isTruncated)

        let whole = try await NtfyClient.decodePoll(Self.body(lines), isTruncated: false, maxLines: 5)
        #expect(whole.messages.map(\.id) == ["a", "b", "c"])
        #expect(!whole.isTruncated, "a body that ends at the limit isn't cut")
        #expect(NtfyClient.maxPollLines == 20_000)
    }

    // THREAT-MODEL I6g
    @Test("F-3feba2da4d: a poll line longer than a stream's is skipped")
    func F_3feba2da4d_longLine() async throws {
        let long = Self.line("long", extra: #","message":"\#(String(repeating: "x", count: NtfyClient.maxLineBytes))""#)
        let poll = try await NtfyClient.decodePoll(Self.body([Self.line("a"), long, Self.line("b")]), isTruncated: false)
        #expect(poll.messages.map(\.id) == ["a", "b"])
    }

    // THREAT-MODEL I6g
    @Test("F-3feba2da4d: a cancelled poll stops decoding, so a deadline covers it")
    func F_3feba2da4d_cancel() async throws {
        let body = Self.body([Self.line("a")])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NtfyClient.decodePoll(body, isTruncated: false)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    // THREAT-MODEL I6g
    @Test("F-3feba2da4d: a poll is decoded off the main actor")
    func F_3feba2da4d_offMain() async throws {
        let body = Self.body(Array(repeating: "{}", count: 5_000))
        let turns = try await mainActorTurns { _ = try await NtfyClient.decodePoll(body, isTruncated: false) }
        #expect(turns > 10)
    }

    // THREAT-MODEL I6g
    @Test("A poll is decoded a batch at a time, limited by count and by bytes (#114)")
    func pollBatches() async throws {
        let small = Self.body((0..<1_201).map { Self.line("m\($0)") })
        let byCount = try await NtfyClient.decodePoll(small, isTruncated: false)
        #expect(byCount.batches.map(\.count) == [500, 500, 201])
        #expect(byCount.messages.map(\.id) == (0..<1_201).map { "m\($0)" })

        // Nearly the longest line there is, so counting alone would let a
        // batch reach the whole 16 MB.
        let extra = #","message":"\#(String(repeating: "x", count: 900_000))""#
        let large = Self.body((0..<4).map { Self.line("m\($0)", extra: extra) })
        #expect(try await NtfyClient.decodePoll(large, isTruncated: false).batches.map(\.count) == [1, 1, 1, 1])

        #expect(NtfyClient.pollBatchMessages <= SyncEngine.storeChunk)
        #expect(NtfyClient.pollBatchBytes == 512 << 10)
    }

    @Test("A line cut across chunks decodes the same, whatever the chunk size (#114)")
    func pollChunkBoundaries() async throws {
        let body = Self.body([Self.line("a"), "", "{}", Self.line("é", extra: #","message":"grüße""#), Self.line("c")])
        for size in [1, 7, 64, body.count] {
            let poll = try await NtfyClient.decodePoll(body, isTruncated: false, chunkSize: size)
            #expect(poll.messages.map(\.id) == ["a", "é", "c"], "\(size)")
            #expect(poll.messages[1].message == "grüße")
        }
    }

    // THREAT-MODEL I6g
    @Test("X-932ea824b7: tags and actions are read only as far as they're stored")
    func X_932ea824b7_elements() throws {
        func decode(_ extra: String) throws -> NtfyMessage {
            try JSONDecoder().decode(NtfyMessage.self, from: Data(Self.line("a", extra: extra).utf8))
        }
        let tags = Array(repeating: #""t""#, count: 1_000).joined(separator: ",")
        #expect(try decode(#","tags":[\#(tags)]"#).tags.count == StoredMessageLimits.maxTags)
        #expect(try decode(#","tags":null,"actions":null"#).tags.isEmpty)

        // Bad ones count: the good one after them is never reached.
        let good = #"{"action":"view","label":"Open","url":"https://example.com"}"#
        let bad = Array(repeating: "0", count: StoredMessageLimits.maxActions).joined(separator: ",")
        #expect(try decode(#","actions":[\#(bad),\#(good)]"#).actions.isEmpty)
        #expect(try decode(#","actions":[0,\#(good)]"#).actions.count == 1)

        let headers = (0...NtfyAction.maxFields).map { #""h\#($0)":"""# }.joined(separator: ",")
        let flooded = #"{"action":"http","label":"Run","url":"https://example.com","headers":{\#(headers)}}"#
        #expect(try decode(#","actions":[\#(flooded),\#(good)]"#).actions.map(\.label) == ["Open"])
    }

    // THREAT-MODEL I6g
    @Test("X-932ea824b7: a single message stops at the first match, or after a few lines")
    func X_932ea824b7_firstMatch() async throws {
        let filler = Array(repeating: "{}", count: NtfyClient.maxSingleLines)
        let near = Self.body(["{}", Self.line("a"), Self.line("a", extra: #","message":"second""#)])
        #expect(try await NtfyClient.firstMessage(in: near) { $0.id == "a" }?.message == nil)
        #expect(try await NtfyClient.firstMessage(in: Self.body(filler + [Self.line("a")])) { $0.id == "a" } == nil)
        #expect(NtfyClient.messageBodyLimit < NtfyClient.singleBodyLimit)
    }

    // THREAT-MODEL I28
    @Test("X-d80fe16d08: an account's bad entries count towards its limit")
    func X_d80fe16d08_badEntriesCount() throws {
        let good = #"{"base_url":"https://ntfy.example.com","topic":"t"}"#
        func entries(bad: Int) throws -> Int {
            let list = (Array(repeating: "0", count: bad) + [good]).joined(separator: ",")
            let json = #"{"role":"user","subscriptions":[\#(list)]}"#
            return try JSONDecoder().decode(NtfyAccount.self, from: Data(json.utf8)).entries.count
        }
        #expect(try entries(bad: NtfyAccount.maxEntries - 1) == 1)
        #expect(try entries(bad: NtfyAccount.maxEntries) == 0)
    }

    // MARK: - Applying a poll

    private func makeSync(
        _ poll: [NtfyMessage], messagesPerTopic: Int = 10_000, removed: @escaping @MainActor (Int) -> Void = { _ in }
    ) async throws -> (SwiftDataStore, SubscriptionSnapshot, SyncEngine) {
        let (store, alerts) = try await makeStoreWithSubscription()
        let stub = StubNtfyAPI()
        stub.pollHandler = { _ in poll }
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            didRemove: { removed($0.messageCount) }, messagesPerTopic: messagesPerTopic
        )
        return (store, alerts, engine)
    }

    // THREAT-MODEL G3
    @Test("X-1a632b575f: a poll of same-second messages is trimmed as it's stored, not all at the end")
    func X_1a632b575f_trimsInChunks() async throws {
        let count = SyncEngine.storeChunk * 5
        var removals: [Int] = []
        let (store, alerts, engine) = try await makeSync(
            (0..<count).map { ntfyEvent("m\($0)") }, messagesPerTopic: 100, removed: { removals.append($0) }
        )

        await engine.refresh()

        #expect(try await store.messageCounts()[alerts.id] == 100)
        #expect(removals.reduce(0, +) == count - 100)
        #expect(removals.allSatisfy { $0 <= SyncEngine.storeChunk })
    }

    // THREAT-MODEL I6b
    @Test("F-e56004b513: deletes in a row go to the store together")
    func F_e56004b513_groupsDeletes() async throws {
        let messages = (0..<20).map { ntfyEvent("m\($0)") }
        let deletes = (0..<20).map { ntfyEvent("d\($0)", event: "message_delete", sequenceID: "m\($0)", time: 1_700_000_010) }
        var removals: [Int] = []
        let (store, alerts, engine) = try await makeSync(messages + deletes, removed: { removals.append($0) })

        await engine.refresh()

        #expect(removals == [20])
        #expect(try await store.messageCounts()[alerts.id] == 0)
    }

    // THREAT-MODEL I6b
    @Test("F-e56004b513: a cancel stops a poll that alternates messages and clears", .timeLimit(.minutes(1)))
    func F_e56004b513_cancelsBetweenEvents() async throws {
        let count = 5_000
        let poll = (0..<count).flatMap { index in
            [ntfyEvent("m\(index)", time: 1_700_000_000 + index),
             ntfyEvent("c\(index)", event: "message_clear", sequenceID: "m\(index)", time: 1_700_000_000 + index)]
        }
        let (store, alerts, engine) = try await makeSync(poll)

        let caller = Task { await engine.refreshUntilCancelled() }
        #expect(try await eventually(timeout: .seconds(20)) { try await store.messageCounts()[alerts.id] ?? 0 > 0 })
        caller.cancel()
        await caller.value

        let stored = try #require(try await store.messageCounts()[alerts.id])
        #expect(stored < count)
        #expect(try await store.lastMessageID(for: alerts.id) == "m\(stored - 1)", "the next poll carries on from here")
    }

    // MARK: - The store

    // THREAT-MODEL G3
    @Test("F-0b4ae236dd: a prune takes aged-out attachments in pages")
    func F_0b4ae236dd_prunesInPages() async throws {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow }, pageSize: 3
        )
        let server = try await store.addServer(Self.server, authKind: .none, usesRelay: true)
        let alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let ids = (0..<8).map { "m\($0)" }
        try await store.upsert(ids.map {
            Sample.message($0, at: TestDate.daysAgo(2), attachment: NtfyAttachment(name: "a", url: "https://ntfy.example.com/file/\($0)"))
        }, subscriptionID: alerts.id, advancesSyncMarker: true)
        let messageIDs = ids.map { MessageID(subscriptionID: alerts.id, ntfyID: $0) }
        for id in messageIDs { try await store.setAttachmentLocalPath("Attachments/x/\(id.ntfyID)/a", id: id) }
        try await store.setRead(messageIDs, true)

        let result = try await store.prune(RetentionRules(attachments: .oneDay), now: TestDate.reference)

        #expect(Set(result.attachmentLocalPaths) == Set(ids.map { "Attachments/x/\($0)/a" }))
        #expect(result.attachmentLocalPaths.count == 8)
        #expect(try await store.attachmentLocalPaths().isEmpty)
        #expect(await store.largestPrunePage == 3)
    }

    // THREAT-MODEL G3
    @Test("F-79b0e788af: a topic's queued clears have a ceiling, and the oldest messages' go first")
    func F_79b0e788af_clearCeiling() async throws {
        let store = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow }, clearsPerTopic: 5
        )
        let server = try await store.addServer(Self.server, authKind: .none, usesRelay: true)
        let alerts = try await store.addSubscription(topic: "alerts", serverID: server.id)
        try await store.upsert(Sample.messages(8), subscriptionID: alerts.id, advancesSyncMarker: true)

        try await store.markAllRead(in: .all, through: .distantFuture)

        #expect(try await store.pendingClears(limit: 100, excluding: []).map(\.sequenceID) == ["m7", "m6", "m5", "m4", "m3"])
        #expect(try await store.unreadCounts().total == 0, "still read here")
    }

    // MARK: - The panes

    // THREAT-MODEL I6b
    @Test("F-5a1c2afb76: sync's reloads of the panes are spaced")
    func F_5a1c2afb76_spacedReloads() async throws {
        let suite = "BoundedWorkTests"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(location: .inMemory, defaultsSuite: suite)

        await environment.sync.refresh()

        #expect(environment.arrivalReload.runs == 1, "sync reloads through the spaced one")
        #expect(environment.arrivalReload.minimumInterval >= .milliseconds(100))
    }

    // MARK: - Images

    // THREAT-MODEL I16b
    @Test("X-cc0469e6a0: an image whose row has gone isn't decoded")
    func X_cc0469e6a0_skipsCancelled() async throws {
        let url = try Self.greyPNG(width: 40, height: 40)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = AttachmentImageCache()
        let gone = Task { await cache.image(at: url, maxPixelSize: 20) }
        gone.cancel()
        #expect(await gone.value == nil)
        #expect(cache.decodeCount == 0)
        #expect(await cache.image(at: url, maxPixelSize: 20) != nil)
        #expect(cache.decodeCount == 1)
    }

    // THREAT-MODEL I16b
    @Test("F-3aae09789d, F-88c62a0034: an image the app wouldn't decode doesn't go on a notification")
    func F_3aae09789d_notificationImage() throws {
        let huge = try Self.greyPNG(width: 8_001, height: 8_000)
        let small = try Self.greyPNG(width: 40, height: 40)
        defer { for url in [huge, small] { try? FileManager.default.removeItem(at: url) } }
        var offered = 0
        #expect(!PushAttachmentLoader.attach(huge) { _ in offered += 1; return false })
        #expect(offered == 0)
        _ = PushAttachmentLoader.attach(small) { _ in offered += 1; return false }
        #expect(offered == 1)
    }

    private static func greyPNG(width: Int, height: Int) throws -> URL {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        let url = FileManager.default.temporaryDirectory.appending(path: "BoundedWorkTests-\(UUID().uuidString).png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    // MARK: - Files

    /// A scratch root with one small file for each of `count` messages.
    private func makeFiles(_ count: Int) throws -> (AttachmentFiles, UUID, [String]) {
        let files = AttachmentFiles(root: FileManager.default.temporaryDirectory.appending(path: "BoundedWorkTests-\(UUID().uuidString)"))
        let topic = UUID()
        let paths = (0..<count).map {
            AttachmentFiles.relativePath(for: MessageID(subscriptionID: topic, ntfyID: "m\($0)"), name: "a.txt", type: nil)
        }
        for path in paths {
            let url = try #require(files.url(for: path))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return (files, topic, paths)
    }

    // THREAT-MODEL I16e
    @Test("X-ff67ee3148: removing files returns before they're deleted, and they all go")
    func X_ff67ee3148_removesOffMain() async throws {
        let (files, _, paths) = try makeFiles(200)
        defer { try? FileManager.default.removeItem(at: files.root) }
        let (store, _) = try await makeStoreWithSubscription()
        let downloader = AttachmentDownloader(
            messages: store, subscriptions: store, credentials: EphemeralCredentialStore(),
            files: files, fetcher: FakeAttachmentFetcher(), preferences: { AttachmentPreferences() }
        )

        downloader.removeFiles(RemovalResult(attachmentLocalPaths: paths))
        #expect(paths.allSatisfy { files.existingFile(for: $0) != nil }, "not deleted on the main actor")

        await downloader.finishRemovals()
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path(percentEncoded: false)).isEmpty)
    }

    // THREAT-MODEL I16e
    @Test("X-9f4dd122ec: the walks over every file leave the main actor free")
    func X_9f4dd122ec_walksOffMain() async throws {
        let (files, topic, paths) = try makeFiles(300)
        defer { try? FileManager.default.removeItem(at: files.root) }

        var sizes: [UUID: Int64] = [:]
        #expect(try await mainActorTurns { sizes = await files.sizeBySubscription() } > 10)
        #expect(sizes[topic, default: 0] > 0)

        var missing: Set<String> = []
        let kept = Set(paths.prefix(1) + ["Attachments/gone/m/a.txt"])
        #expect(try await mainActorTurns {
            missing = await files.sweepOrphans(keeping: kept, installedBefore: .now.addingTimeInterval(60))
        } > 10)
        #expect(missing == ["Attachments/gone/m/a.txt"])
        #expect(files.existingFile(for: paths[0]) != nil)
        #expect(files.existingFile(for: paths[1]) == nil)
    }
}
