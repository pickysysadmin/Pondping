//
//  AttachmentLeftoversTests.swift
//  PondpingTests
//

import Foundation
import Testing
import UserNotifications
@testable import Pondping

/// Attachment files that ended up outside the storage cap, or outlived their
/// message (#101). Each test is named after its audit finding. The app's
/// downloader and the extension's loader get a temporary folder of their own,
/// so "nothing left behind" is a check of the whole folder.
@MainActor
@Suite("Attachment leftovers")
struct AttachmentLeftoversTests {

    let store: SwiftDataStore
    let fetcher = FakeAttachmentFetcher()
    let files: AttachmentFiles
    let temporary: AttachmentTemporaryFiles
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot
    let now = TestDate.reference

    init() async throws {
        store = try makeTestStore()
        server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PondpingLeftovers-\(UUID().uuidString)", directoryHint: .isDirectory)
        files = AttachmentFiles(root: root.appending(path: "group", directoryHint: .isDirectory))
        temporary = AttachmentTemporaryFiles(directory: root.appending(path: "tmp", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: temporary.directory, withIntermediateDirectories: true)
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temporary.directory.path(percentEncoded: false))
    }

    /// Makes every install fail: `Attachments` is a file, not a folder.
    private func blockInstalls() throws {
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        try Data().write(to: files.directory)
    }

    private func attachment(_ name: String = "a.png", type: String? = "image/png") -> NtfyAttachment {
        NtfyAttachment(name: name, type: type, size: 1_000, expires: now.addingTimeInterval(3_600),
                       url: "https://ntfy.example.com/file/\(UUID().uuidString)")
    }

    @discardableResult
    private func receive(_ id: String, _ attachment: NtfyAttachment?, at time: Date = TestDate.reference) async throws -> MessageSnapshot {
        try await store.upsert([Sample.message(id, at: time, attachment: attachment)], subscriptionID: subscription.id, advancesSyncMarker: false)
        return try await stored(id)
    }

    private func stored(_ id: String) async throws -> MessageSnapshot {
        try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: id)))
    }

    private func update(_ id: String, of sequenceID: String, _ attachment: NtfyAttachment?) -> NtfyMessage {
        NtfyMessage(id: id, sequenceID: sequenceID, time: now.addingTimeInterval(60), topic: "alerts",
                    message: "new", attachment: attachment)
    }

    private func makeDownloader(deadline: Duration = .seconds(60)) -> AttachmentDownloader {
        AttachmentDownloader(
            messages: store, subscriptions: store, credentials: EphemeralCredentialStore(),
            files: files, fetcher: fetcher, temporaryFiles: temporary,
            preferences: { AttachmentPreferences() },
            now: { TestDate.reference },
            automaticDeadline: { _ in deadline }
        )
    }

    private func makeLoader(retention: RetentionRules = RetentionRules()) -> PushAttachmentLoader {
        PushAttachmentLoader(
            files: files, fetcher: fetcher, credentials: EphemeralCredentialStore(), messages: store,
            preferences: AttachmentPreferences(), retention: retention, temporaryFiles: temporary
        )
    }

    // MARK: - Downloads

    // THREAT-MODEL I16c
    @Test("F-5399461430: the app deletes a download it couldn't install")
    func f_5399461430_failedInstall() async throws {
        try blockInstalls()
        let message = try await receive("a1", attachment())
        let downloader = makeDownloader()

        await downloader.downloadPending()
        await downloader.download(message.id)

        #expect(fetcher.requests.count == 2, "the sweep's and the tap's")
        #expect(try await stored("a1").attachment?.localPath == nil)
        #expect(try leftovers() == [])
    }

    // THREAT-MODEL I16c
    @Test("X-bd5641b6a9, X-c1aa9aedab: the extension deletes a download it couldn't install")
    func x_bd5641b6a9_failedInstallInExtension() async throws {
        try blockInstalls()
        let message = try await receive("a1", attachment())

        #expect(await makeLoader().load(message, server: server, isRepeatedPush: false, now: now) == nil)
        #expect(fetcher.requests.count == 1)
        #expect(try leftovers() == [])
    }

    // THREAT-MODEL I16c
    @Test("X-3ed6246248, X-754be84b7e, X-a74fcefc5f: a download that finishes as its deadline passes is deleted")
    func x_754be84b7e_finishesAtDeadline() async throws {
        try await receive("a1", attachment())
        // Cancelled by the deadline, and finishes anyway: the last bytes were
        // already in, so nothing checked for cancellation again.
        fetcher.whileDownloading { try? await Task.sleep(for: .seconds(3_600)) }
        let downloader = makeDownloader(deadline: .milliseconds(50))

        await downloader.downloadPending()

        #expect(downloader.state(for: try await stored("a1"), server: server) == .failed(AttachmentDownloader.tooSlowDescription))
        #expect(try leftovers() == [])
    }

    // THREAT-MODEL I16c
    @Test("X-8871d817de, X-569c5d24ca: what a killed process left is deleted; files in use and other files stay")
    func x_8871d817de_leftoversOfADeadProcess() async throws {
        func write(_ url: URL, age: TimeInterval) throws {
            try Data("x".utf8).write(to: url)
            try setAge(url, age)
        }
        func setAge(_ url: URL, _ age: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-age)], ofItemAtPath: url.path(percentEncoded: false))
        }
        let partial = temporary.newFile()
        try write(partial, age: 3_600)
        // A notification copy: a folder.
        let copied = temporary.newFile()
        try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
        try write(copied.appending(path: "a.png"), age: 3_600)
        try setAge(copied, 3_600)
        try write(temporary.directory.appending(path: "someone-elses"), age: 3_600)
        let current = temporary.newFile()

        let downloader = makeDownloader()
        try write(current, age: -1)
        await downloader.removeOrphans()

        #expect(try Set(leftovers()) == [current.lastPathComponent, "someone-elses"])
    }

    // MARK: - The notification's copy

    private static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    // THREAT-MODEL I16c
    @Test("F-2c1dbb5760, F-c93bfe8d71, F-a7d6922f2f: a copy the system refuses is deleted")
    func f_2c1dbb5760_refusedImage() throws {
        let kept = files.root.appending(path: "x.notanimage")
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        // A real image, so it's the system that refuses, for its extension.
        try #require(Data(base64Encoded: Self.png)).write(to: kept)
        var applied = false

        #expect(!PushAttachmentLoader.attach(kept, temporaryFiles: temporary) { _ in applied = true; return true })
        #expect(!applied, "the system took a file this test needs it to refuse")
        #expect(try leftovers() == [])
        #expect(FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
    }

    // THREAT-MODEL I16c
    @Test("X-400c642fae, X-bec41404d6: a copy made after the time ran out is deleted; one that's used stays")
    func x_400c642fae_tooLateForTheNotification() throws {
        let kept = files.root.appending(path: "a.png")
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        try #require(Data(base64Encoded: Self.png)).write(to: kept)
        var offered = 0

        #expect(!PushAttachmentLoader.attach(kept, temporaryFiles: temporary) { _ in offered += 1; return false })
        #expect(try leftovers() == [])

        #expect(PushAttachmentLoader.attach(kept, temporaryFiles: temporary) { _ in offered += 1; return true })
        #expect(offered == 2)
        #expect(FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)), "the app's file isn't the one handed over")
    }

    // MARK: - Names

    // THREAT-MODEL I17
    @Test("F-e98e4e1928: no name becomes `..`, or a hidden file", arguments: [
        "! ..", ". ..", " . . ..", "..", ". .hidden", ".\u{301}hidden", "$.%.&.",
    ])
    func f_e98e4e1928_names(name: String) throws {
        for type in [nil, "image/png"] {
            let path = AttachmentFiles.relativePath(
                for: MessageID(subscriptionID: subscription.id, ntfyID: "a1"), name: name, type: type
            )
            let file = try #require(path.split(separator: "/").last)
            #expect(file.unicodeScalars.first != ".", "\(path)")
            let source = temporary.newFile()
            try Data("x".utf8).write(to: source)
            #expect(throws: Never.self, "\(path)") { try files.install(source, at: path) }
        }
    }

    // MARK: - Files an update replaced

    // THREAT-MODEL I16c
    @Test("X-5d5af58837: an update that changes or drops the attachment reports the old file", arguments: [true, false])
    func x_5d5af58837_reportsSupersededFile(hasNewFile: Bool) async throws {
        try await receive("a1", attachment())
        await makeDownloader().downloadPending()
        let old = try #require(try await stored("a1").attachment?.localPath)

        let next = update("a2", of: "a1", hasNewFile ? attachment("b.png") : nil)
        let result = try await store.upsert([next], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(result.supersededAttachmentPaths == [old])
        // The same message again has nothing more to report.
        let again = try await store.upsert([next], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(again.supersededAttachmentPaths == [])
    }

    @Test("X-5d5af58837: an update that keeps the attachment keeps its file")
    func x_5d5af58837_sameFileStays() async throws {
        let same = attachment()
        try await receive("a1", same)
        await makeDownloader().downloadPending()

        let result = try await store.upsert([update("a2", of: "a1", same)], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(result.supersededAttachmentPaths == [])
        #expect(files.existingFile(for: try await stored("a2").attachment?.localPath) != nil)
    }

    // THREAT-MODEL I16c
    @Test("X-5d5af58837: sync deletes the replaced file at once")
    func x_5d5af58837_sync() async throws {
        try await receive("a1", attachment())
        let downloader = makeDownloader()
        await downloader.downloadPending()
        let old = try #require(try await stored("a1").attachment?.localPath)
        #expect(files.existingFile(for: old) != nil)
        let next = update("a2", of: "a1", attachment("b.png"))
        let stub = StubNtfyAPI()
        stub.pollHandler = { _ in [next] }
        let engine = SyncEngine(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(), makeAPI: stub.factory,
            didRemove: { downloader.removeFiles($0) }
        )

        await engine.refresh()
        await downloader.finishRemovals()

        #expect(try await stored("a2").attachment?.localPath == nil)
        #expect(files.existingFile(for: old) == nil)
    }

    // THREAT-MODEL I16c
    @Test("X-5d5af58837: a push deletes the replaced file too")
    func x_5d5af58837_push() async throws {
        try await receive("a1", attachment())
        await makeDownloader().downloadPending()
        let old = try #require(try await stored("a1").attachment?.localPath)
        let next = update("abcDEF123456", of: "a1", nil)
        let files = files
        let handler = PushHandler(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            fetchMessage: { _, _, _, _ in next }, removeFiles: { files.remove($0) }, quietenGeneric: {}, emojiTable: [:]
        )

        _ = await handler.handle(userInfo: PushSample.userInfo(hash: RelayTargetsTests.alertsHash))

        #expect(try await stored("abcDEF123456").sequenceID == "a1")
        #expect(files.existingFile(for: old) == nil)
    }

    // MARK: - Retention in the extension

    // THREAT-MODEL I16d
    @Test("X-87651d28a7: a replayed push doesn't bring back a file retention removed")
    func x_87651d28a7_agedOut() async throws {
        let rules = RetentionRules(attachments: .oneDay)
        let old = try await receive("old", attachment(), at: TestDate.daysAgo(2))
        #expect(await makeLoader(retention: rules).load(old, server: server, isRepeatedPush: false, now: now) != nil, "unread is kept, as in the app")

        try await store.setRead(old.id, true)
        let removed = try await store.prune(rules, now: now)
        files.remove(removed.attachmentLocalPaths)
        #expect(removed.attachmentLocalPaths.count == 1)

        #expect(await makeLoader(retention: rules).load(try await stored("old"), server: server, isRepeatedPush: false, now: now) == nil)
        #expect(fetcher.requests.count == 1)

        // Read, but new enough to keep.
        let new = try await receive("new", attachment())
        try await store.setRead(new.id, true)
        #expect(await makeLoader(retention: rules).load(try await stored("new"), server: server, isRepeatedPush: false, now: now) != nil)
    }
}
