//
//  AttachmentShareTests.swift
//  PondpingTests
//

import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import UserNotifications
@testable import Pondping

/// Attachment downloads after the fifth audit (#126): a share for each topic,
/// room reserved in the extension, repeats skipped, names that install,
/// failures forgotten, a fixed `Accept-Language` and every image checked.
/// Each test is named after its finding.
@MainActor
@Suite("Attachment share and bounds")
struct AttachmentShareTests {

    let store: SwiftDataStore
    let credentials = EphemeralCredentialStore()
    let fetcher = FakeAttachmentFetcher()
    let files: AttachmentFiles
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot
    let other: SubscriptionSnapshot
    let now = TestDate.reference

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        other = try await store.addSubscription(topic: "backups", serverID: server.id)
        files = AttachmentFiles(root: FileManager.default.temporaryDirectory
            .appending(path: "PondpingShare-\(UUID().uuidString)", directoryHint: .isDirectory))
    }

    private func attachment(_ name: String = "a.png", size: Int64? = 3_000) -> NtfyAttachment {
        NtfyAttachment(name: name, type: "image/png", size: size, expires: now.addingTimeInterval(3 * 3_600),
                       url: "https://ntfy.example.com/file/\(UUID().uuidString)")
    }

    @discardableResult
    private func receive(
        _ id: String, _ attachment: NtfyAttachment, in topic: SubscriptionSnapshot? = nil, after: TimeInterval = 0
    ) async throws -> MessageSnapshot {
        let topic = topic ?? subscription
        try await store.upsert(
            [Sample.message(id, at: now.addingTimeInterval(after), attachment: attachment)],
            subscriptionID: topic.id, advancesSyncMarker: true
        )
        return try await stored(id, in: topic)
    }

    private func stored(_ id: String, in topic: SubscriptionSnapshot? = nil) async throws -> MessageSnapshot {
        try #require(try await store.message(id: MessageID(subscriptionID: (topic ?? subscription).id, ntfyID: id)))
    }

    private func makeDownloader(storage: AttachmentStorage = .unlimited) -> AttachmentDownloader {
        AttachmentDownloader(
            messages: store, subscriptions: store, credentials: credentials, files: files, fetcher: fetcher,
            preferences: { AttachmentPreferences() }, now: { TestDate.reference },
            measureStorage: { storage }
        )
    }

    private func makeLoader(
        _ storage: AttachmentStorage = .unlimited, reservations: AttachmentReservations = AttachmentReservations()
    ) -> PushAttachmentLoader {
        PushAttachmentLoader(
            files: files, fetcher: fetcher, credentials: credentials, messages: store,
            preferences: AttachmentPreferences(), retention: RetentionRules(),
            measureStorage: { storage }, reservations: reservations
        )
    }

    private func load(_ loader: PushAttachmentLoader, _ message: MessageSnapshot, isRepeated: Bool = false) async -> URL? {
        await loader.load(message, server: server, isRepeatedPush: isRepeated, now: now)
    }

    /// Room for `room` bytes under the total, used by neither topic here.
    private func underTotal(room: Int64) -> AttachmentStorage {
        AttachmentStorage(usedBytes: AttachmentStorage.totalLimit - room, availableBytes: 100_000_000_000)
    }

    /// `subscription` holding `bytes`.
    private func holding(_ bytes: Int64) -> AttachmentStorage {
        AttachmentStorage(usedBytes: bytes, availableBytes: 100_000_000_000, usedByTopic: [subscription.id: bytes])
    }

    // MARK: - X-2ce720848d: a share for each topic

    private func decide(_ storage: AttachmentStorage, topic: UUID, tapped: Bool = false) -> AttachmentDecision {
        AttachmentPolicy.decide(
            AttachmentSnapshot(name: "a.png", type: "image/png", size: 3_000, expires: nil,
                               url: "https://ntfy.example.com/file/a.png", localPath: nil),
            hasLocalCopy: false, origin: .server, preferences: AttachmentPreferences(), topic: topic,
            storage: storage, now: now, isUserInitiated: tapped
        )
    }

    // THREAT-MODEL I16a
    @Test("X-2ce720848d: a topic over half the total starts nothing, others still do, and a tap still downloads (#126)")
    func x_2ce720848d_policy() {
        let half = AttachmentStorage.totalLimit / 2
        #expect(AttachmentStorage.topicLimit == half)
        let download = AttachmentDecision.download(allowsExpensiveNetwork: true, maxBytes: 15_000_000)
        #expect(decide(holding(half), topic: subscription.id) == download, "half is not more than half")
        #expect(decide(holding(half + 1), topic: subscription.id) == .skip(.topicLimitReached))
        #expect(decide(holding(half + 1), topic: other.id) == download)
        #expect(decide(holding(half + 1), topic: subscription.id, tapped: true)
                == .download(allowsExpensiveNetwork: true, maxBytes: AttachmentPolicy.tapLimit(declaredSize: 3_000)))
        // When everything is full, that's the reason given.
        #expect(decide(holding(AttachmentStorage.totalLimit), topic: subscription.id) == .skip(.storageLimitReached))
    }

    // THREAT-MODEL I16a
    @Test("X-2ce720848d: the sweep counts what it installs towards its topic, and says why it stopped (#126)")
    func x_2ce720848d_sweep() async throws {
        fetcher.respond { _ in Data(count: 3_000) }
        let older = try await receive("m1", attachment())
        try await receive("m2", attachment(), after: 60)
        try await receive("b1", attachment(), in: other)
        let downloader = makeDownloader(storage: holding(AttachmentStorage.topicLimit - 1_000))

        await downloader.downloadPending()

        #expect(try await stored("m2").attachment?.localPath != nil, "newest first")
        #expect(try await stored("m1").attachment?.localPath == nil, "m2 took the topic past its share")
        #expect(try await stored("b1", in: other).attachment?.localPath != nil)
        #expect(fetcher.requests.count == 2)
        let waiting = try await stored("m1")
        #expect(downloader.state(for: waiting, server: server) == .available(.topicLimitReached))
        let text = AttachmentSection.statusText(
            for: .available(.topicLimitReached), attachment: try #require(waiting.attachment), origin: .server, now: now
        )
        #expect(text.hasPrefix("This topic's attachments take up more than"), "\(text)")
        #expect(text.contains("2.5 GB"), "\(text)")

        await downloader.download(older.id)
        #expect(try await stored("m1").attachment?.localPath != nil, "a tap still downloads")
    }

    @Test("X-2ce720848d: each topic's part is measured in the same walk as the total (#126)")
    func x_2ce720848d_measures() async throws {
        for (topic, bytes) in [(subscription.id, 10_000), (subscription.id, 20_000), (other.id, 5_000)] {
            let source = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString)")
            try Data(count: bytes).write(to: source)
            let id = MessageID(subscriptionID: topic, ntfyID: UUID().uuidString)
            try files.install(source, at: AttachmentFiles.relativePath(for: id, name: "a.bin", type: nil))
        }
        let storage = await files.measureStorage()
        let first = try #require(storage.usedByTopic[subscription.id])
        let second = try #require(storage.usedByTopic[other.id])
        #expect(first >= 30_000 && second >= 5_000 && second < first)
        #expect(storage.usedBytes == first + second)
        #expect(await files.sizeBySubscription() == storage.usedByTopic)
    }

    // THREAT-MODEL I16a
    @Test("X-2ce720848d: the extension skips for a topic over its share (#126)")
    func x_2ce720848d_extension() async throws {
        let message = try await receive("m1", attachment())
        let storage = holding(AttachmentStorage.topicLimit + 1)
        #expect(await load(makeLoader(storage), message) == nil)
        #expect(fetcher.requests.isEmpty)
    }

    // MARK: - F-91976316d5: the extension reserves room

    nonisolated final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    // THREAT-MODEL I16a
    @Test("F-91976316d5: a push under way holds its room, so another doesn't count on it (#126)")
    func f_91976316d5_concurrent() async throws {
        let reservations = AttachmentReservations()
        let loader = makeLoader(underTotal(room: 7_000), reservations: reservations)
        let first = try await receive("m1", attachment(size: nil))
        let second = try await receive("m2", attachment(size: nil), in: other)
        let server = server, now = now
        let secondFile = Box<URL?>(nil)
        let isFirst = Box(true)
        fetcher.whileDownloading {
            guard isFirst.value else { return }
            isFirst.value = false
            secondFile.value = await loader.load(second, server: server, isRepeatedPush: false, now: now)
        }

        #expect(await load(loader, first) != nil)

        #expect(secondFile.value == nil)
        #expect(fetcher.requests.map(\.maxBytes) == [7_000])
    }

    // THREAT-MODEL I16a
    @Test("F-91976316d5: a file another push installs during the walk is still counted (#126)")
    func f_91976316d5_installedDuringMeasure() async throws {
        let reservations = AttachmentReservations()
        fetcher.respond { _ in Data(count: 3_000) }
        let first = try await receive("m1", attachment())
        let second = try await receive("m2", attachment(size: 4_000), in: other)
        let room = underTotal(room: 5_000)
        let loader = makeLoader(room, reservations: reservations)
        let server = server, now = now
        // The second push's walk runs before the first file lands.
        let slow = PushAttachmentLoader(
            files: files, fetcher: fetcher, credentials: credentials, messages: store,
            preferences: AttachmentPreferences(), retention: RetentionRules(),
            measureStorage: {
                _ = await loader.load(first, server: server, isRepeatedPush: false, now: now)
                return room
            },
            reservations: reservations
        )

        #expect(await load(slow, second) == nil)
        #expect(fetcher.requests.count == 1)
    }

    // THREAT-MODEL I16a
    @Test("F-91976316d5: a failed or cancelled download gives its room back (#126)")
    func f_91976316d5_released() async throws {
        let reservations = AttachmentReservations()
        let loader = makeLoader(underTotal(room: 7_000), reservations: reservations)
        let failing = try await receive("m1", attachment(size: nil))
        let stalled = try await receive("m2", attachment(size: nil))
        let last = try await receive("m3", attachment(size: nil))

        fetcher.respond { _ in throw URLError(.badServerResponse) }
        #expect(await load(loader, failing) == nil)

        let stalledURL = try #require(stalled.attachment?.url)
        fetcher.stall { $0.absoluteString == stalledURL }
        let server = server, now = now
        let task = Task { await loader.load(stalled, server: server, isRepeatedPush: false, now: now) }
        // Bounded, so a hold that isn't given back fails instead of hanging.
        for _ in 0..<400 where fetcher.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        #expect(await task.value == nil)

        fetcher.respond { _ in Data("file".utf8) }
        #expect(await load(loader, last) != nil)
        #expect(fetcher.requests.map(\.maxBytes) == [7_000, 7_000, 7_000])
    }

    // MARK: - X-f55c727aee: repeats

    // THREAT-MODEL I16f
    @Test("X-f55c727aee: a repeated push downloads nothing, and the app's sweep still gets a file that failed (#126)")
    func x_f55c727aee_repeat() async throws {
        let message = try await receive("m1", attachment())
        fetcher.respond { _ in throw URLError(.networkConnectionLost) }
        #expect(await load(makeLoader(), message) == nil)
        #expect(fetcher.requests.count == 1)

        #expect(await load(makeLoader(), message, isRepeated: true) == nil)
        #expect(fetcher.requests.count == 1, "the replay cost nothing")

        fetcher.respond { _ in Data("file".utf8) }
        let downloader = makeDownloader()
        await downloader.downloadPending()
        let kept = try await stored("m1")
        #expect(kept.attachment?.localPath != nil)
        // A repeat still puts a kept file on the notification.
        #expect(await load(makeLoader(), kept, isRepeated: true) != nil)
        #expect(fetcher.requests.count == 2)
    }

    // MARK: - X-f55c727aee: names

    private nonisolated static let names: [String] = [
        "a" + String(repeating: "\u{301}", count: 200) + ".png",
        "é" + String(repeating: "\u{301}", count: 31) + ".png",
        String(repeating: "a" + String(repeating: "\u{301}\u{323}", count: 20), count: 5) + ".log",
        String(repeating: "한", count: 120) + ".txt",
        String(repeating: "é", count: 200) + ".log",
        String(repeating: "漢", count: 250) + ".pdf",
        String(repeating: "\u{1F82}", count: 120),
        String(repeating: "\u{1100}", count: 400) + ".png",
        String(repeating: "𠀀", count: 120) + ".bin",
        "report." + String(repeating: "한", count: 9),
        "." + String(repeating: "\u{301}", count: 3) + String(repeating: "x", count: 300),
        "\u{301} \u{301}.png",
    ]

    // THREAT-MODEL I17
    @Test("X-f55c727aee: every accepted name can be installed (#126)", arguments: names)
    func x_f55c727aee_names(name: String) throws {
        let id = MessageID(subscriptionID: subscription.id, ntfyID: "m1")
        let path = AttachmentFiles.relativePath(for: id, name: name, type: "image/png")
        let source = FileManager.default.temporaryDirectory.appending(path: "name-\(UUID().uuidString)")
        try Data("x".utf8).write(to: source)

        let installed = try files.install(source, at: path)

        #expect(files.existingFile(for: path) != nil)
        let file = installed.lastPathComponent
        #expect(!file.hasPrefix("."), "\(file.debugDescription)")
        #expect(!(file as NSString).pathExtension.isEmpty, "\(file.debugDescription)")
        #expect(file.decomposedStringWithCanonicalMapping.utf8.count <= 240)
    }

    @Test("X-f55c727aee: long names keep their extension and whole characters, and short ones are unchanged (#126)")
    func x_f55c727aee_shortening() {
        let id = MessageID(subscriptionID: subscription.id, ntfyID: "m1")
        func file(_ name: String) -> String {
            (AttachmentFiles.relativePath(for: id, name: name, type: nil) as NSString).lastPathComponent
        }
        #expect(file("backup 2026-12-23.log") == "backup 2026-12-23.log")
        #expect(file("Überprüfung résumé.pdf") == "Überprüfung résumé.pdf")
        let hangul = file(String(repeating: "한", count: 120) + ".txt")
        #expect(hangul.hasSuffix("한.txt"), "\(hangul)")
        let ascii = file(String(repeating: "a", count: 300) + ".tar")
        #expect(ascii == String(repeating: "a", count: 110) + ".tar")
    }

    @Test("X-f55c727aee: a file saved under an old name still opens (#126)")
    func x_f55c727aee_oldNames() throws {
        // As the old rules wrote it: composed, and longer than a name is now.
        let path = "Attachments/\(subscription.id.uuidString)/m1/" + String(repeating: "é", count: 110) + ".log"
        let source = FileManager.default.temporaryDirectory.appending(path: "old-\(UUID().uuidString)")
        try Data("x".utf8).write(to: source)
        try files.install(source, at: path)
        #expect(files.existingFile(for: path) != nil)
    }

    // MARK: - F-f163a69a70: failures forgotten

    nonisolated enum Route: CaseIterable, Sendable {
        case readerDelete, serverDelete, trim, retention, deleteAllRead, unsubscribe, removeServer, update
    }

    // THREAT-MODEL G3
    @Test("F-f163a69a70: a failed download is forgotten when its message goes, and not before (#126)",
          arguments: Route.allCases)
    func f_f163a69a70_forgotten(route: Route) async throws {
        fetcher.respond { _ in throw AttachmentFetchError.gone }
        let message = try await receive("m1", attachment(), after: -30 * 86_400)
        let downloader = makeDownloader()
        await downloader.downloadPending()
        #expect(downloader.rememberedCount == 1)

        // While the message is there, the failure holds: no retry loop.
        downloader.removeFiles(RemovalResult(messageCount: 1))
        await downloader.finishForgetting()
        await downloader.downloadPending()
        #expect(downloader.rememberedCount == 1)
        #expect(fetcher.requests.count == 1)

        var removal = RemovalResult()
        switch route {
        case .readerDelete:
            removal = try await store.deleteMessages([message.id], sendsToServer: false).removal
        case .serverDelete:
            removal = try await store.deleteMessages(
                deletedAt: [message.sequenceID: message.time.addingTimeInterval(60)], subscriptionID: subscription.id
            )
        case .trim:
            try await receive("m2", NtfyAttachment(name: "b", url: "https://files.elsewhere.example/b"), after: 60)
            removal = try await store.trim(subscriptionID: subscription.id, keeping: 1)
        case .retention:
            removal = try await store.prune(RetentionRules(messages: .oneWeek, keepsUnread: false), now: now)
        case .deleteAllRead:
            try await store.setRead(message.id, true)
            removal = try await store.deleteAllRead()
        case .unsubscribe:
            removal = try await store.deleteSubscription(id: subscription.id)
        case .removeServer:
            removal = try await store.deleteServer(id: server.id)
        case .update:
            // A new version takes the row, with no removal to say so.
            try await store.upsert(
                [NtfyMessage(id: "m2", sequenceID: "m1", time: message.time.addingTimeInterval(5),
                             topic: "alerts", message: "Updated")],
                subscriptionID: subscription.id, advancesSyncMarker: true
            )
        }
        #expect(try await store.message(id: message.id) == nil, "the route removed it")
        if route == .update {
            await downloader.downloadPending()
        } else {
            downloader.removeFiles(removal)
            await downloader.finishForgetting()
        }

        #expect(downloader.rememberedCount == 0)
    }

    // THREAT-MODEL G3
    @Test("F-f163a69a70: a download that fails after its message went leaves nothing behind (#126)")
    func f_f163a69a70_lateFailure() async throws {
        let message = try await receive("m1", attachment())
        let store = store
        fetcher.whileDownloading {
            _ = try? await store.deleteMessages([message.id], sendsToServer: false)
        }
        fetcher.respond { _ in throw AttachmentFetchError.gone }
        let downloader = makeDownloader()

        await downloader.download(message.id)

        #expect(fetcher.requests.count == 1)
        #expect(downloader.rememberedCount == 0)
    }

    // MARK: - F-b18fd599c2: every image

    /// Colour, because HEIC won't encode grey. `shade` keeps neighbouring
    /// frames different, so an encoder doesn't merge them.
    private func image(_ side: Int, shade: Int = 0) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: CGFloat(shade % 2), green: CGFloat(shade % 7) / 7, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try #require(context.makeImage())
    }

    private func imageFile(_ type: UTType, sides: [Int]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "images-\(UUID().uuidString)." + (type.preferredFilenameExtension ?? "img"))
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, sides.count, nil)
        )
        for (index, side) in sides.enumerated() {
            try autoreleasepool {
                CGImageDestinationAddImage(destination, try image(side, shade: index), nil)
            }
        }
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    // THREAT-MODEL I16b
    @Test("F-b18fd599c2: a file with any image over the limit stays off the notification (#126)")
    func f_b18fd599c2_anyImage() throws {
        // A small first image and one just over 64 megapixels.
        let file = try imageFile(.heic, sides: [64, 8_001])
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!AttachmentImageLimits.isRefused(file), "image 0 alone passes")

        var reached = false
        #expect(!PushAttachmentLoader.attach(file) { _ in reached = true; return true })
        #expect(!reached)
        // In any place, not only the last.
        let middle = try imageFile(.tiff, sides: [10, 200, 10])
        #expect(AttachmentImageLimits.isRefusedForNotification(middle, maxPixels: 10_000))
    }

    // THREAT-MODEL I16b
    @Test("F-b18fd599c2: ordinary animations go on the notification (#126)", arguments: [UTType.gif, .png, .heic])
    func f_b18fd599c2_animations(type: UTType) throws {
        let file = try imageFile(type, sides: Array(repeating: 64, count: 30))
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!AttachmentImageLimits.isRefusedForNotification(file))
        #expect(PushAttachmentLoader.attach(file) { _ in true })
    }

    // THREAT-MODEL I16b
    @Test("F-b18fd599c2: a file with more images than are worth reading stays off (#126)")
    func f_b18fd599c2_tooMany() throws {
        #expect(AttachmentImageLimits.maxNotificationImages == 1_000)
        let file = try imageFile(.gif, sides: Array(repeating: 2, count: 1_001))
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(AttachmentImageLimits.isRefusedForNotification(file))
        #expect(!AttachmentImageLimits.isRefusedForNotification(file, maxImages: 1_001))
    }

    /// A GIF of 1×1 pixels made of these blocks.
    private func gif(_ blocks: [[UInt8]]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "frames-\(UUID().uuidString).gif")
        let header: [UInt8] = Array("GIF89a".utf8) + [1, 0, 1, 0, 0x80, 0, 0] + [0, 0, 0, 255, 255, 255]
        try Data(header + blocks.joined()).write(to: url)
        return url
    }

    /// #131: ImageIO's first header read keeps memory for every frame, and
    /// took the extension to 39.8 MB on an iPad. The count has to come first.
    // THREAT-MODEL I16b
    @Test("A GIF's frames are counted before ImageIO reads it (#131)")
    func gifFramesCountedFirst() throws {
        let frame: [UInt8] = [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 1, 0x44, 0]
        let withTable: [UInt8] = [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0x80, 1, 2, 3, 4, 5, 6, 2, 1, 0x44, 0]
        let delay: [UInt8] = [0x21, 0xF9, 4, 0, 0, 0, 0, 0]
        let unknown: [UInt8] = [0x21, 0x99, 0]
        func frames(_ count: Int, _ block: [UInt8]) -> [[UInt8]] { Array(repeating: block, count: count) }
        // What ImageIO counts, for each shape, is what this counts.
        for (blocks, count) in [
            (frames(20, frame) + [[0x3B]], 20),
            (frames(20, delay + frame) + [[0x3B]], 20),
            (frames(20, withTable), 20),
            ([frame, unknown] + frames(20, frame), 21),
            ([frame, [0x3B]] + frames(20, frame), 1),
            ([frame, [0x77]] + frames(20, frame), 1),
        ] {
            let file = try gif(blocks)
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(AttachmentImageLimits.source(file).map(CGImageSourceGetCount) == count)
            #expect(AttachmentImageLimits.hasMoreGIFFrames(than: count - 1, in: file))
            #expect(!AttachmentImageLimits.hasMoreGIFFrames(than: count, in: file))
        }

        // Refused without opening it: opening is what costs the memory.
        let hostile = try gif(frames(1_001, frame) + [[0x3B]])
        defer { try? FileManager.default.removeItem(at: hostile) }
        var opened = false
        #expect(AttachmentImageLimits.isRefusedForNotification(hostile) { opened = true; return AttachmentImageLimits.source($0) })
        #expect(!opened)
        let ordinary = try gif(frames(1_000, frame) + [[0x3B]])
        defer { try? FileManager.default.removeItem(at: ordinary) }
        #expect(!AttachmentImageLimits.isRefusedForNotification(ordinary) { opened = true; return AttachmentImageLimits.source($0) })
        #expect(opened)
    }

    // MARK: - F-b6845ad9a4: Accept-Language

    @Test("F-b6845ad9a4: attachment requests send the relay's fixed language (#126)")
    func f_b6845ad9a4_value() {
        #expect(AttachmentFetcher.acceptLanguage == RelayClient.acceptLanguage)
        #expect(AttachmentFetcher.acceptLanguage == "*")
    }

    /// iOS only, as `HTTPActionWireTests`: the sandboxed Mac app may not
    /// listen. CFNetwork adds its own header to the bytes, not to the
    /// `URLRequest`, so only the wire shows it.
    #if os(iOS)
    // THREAT-MODEL I15
    @Test("F-b6845ad9a4: no device language on the wire, before or after a redirect (#126)",
          .timeLimit(.minutes(1)))
    func f_b6845ad9a4_onTheWire() async throws {
        let target = try await LoopbackRecorder.start()
        defer { target.stop() }
        let first = try await LoopbackRecorder.start(response:
            "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(target.port)/there\r\n"
            + "Content-Length: 0\r\nConnection: close\r\n\r\n")
        defer { first.stop() }
        let destination = FileManager.default.temporaryDirectory.appending(path: "lang-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }

        // As a tap on an external link: redirects followed, no credentials.
        try await AttachmentFetcher().fetch(
            try #require(URL(string: "http://127.0.0.1:\(first.port)/here")), credentials: nil,
            followsRedirectsOffOrigin: true, allowsExpensiveNetwork: true, maxBytes: 1_000, to: destination
        )

        for server in [first, target] {
            let sent = try #require(try await server.requests(atLeast: 1).first)
            let languages = sent.components(separatedBy: "\r\n").filter { $0.lowercased().hasPrefix("accept-language:") }
            #expect(languages == ["Accept-Language: *"], "\(sent)")
        }
    }
    #endif
}
