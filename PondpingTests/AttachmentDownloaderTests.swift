//
//  AttachmentDownloaderTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// A scripted fetcher: records each request and answers from `respond`.
nonisolated final class FakeAttachmentFetcher: AttachmentFetching, @unchecked Sendable {

    struct Request: Sendable, Equatable {
        let url: URL
        let credentials: NtfyCredentials?
        var followsRedirectsOffOrigin = false
        let allowsExpensiveNetwork: Bool
        let maxBytes: Int64?
    }

    private let lock = NSLock()
    private var recorded: [Request] = []
    private var responder: @Sendable (URL) throws -> Data = { _ in Data("file".utf8) }
    private var hook: (@Sendable () async -> Void)?
    private var stalls: @Sendable (URL) -> Bool = { _ in false }

    var requests: [Request] { lock.withLock { recorded } }

    func respond(_ responder: @escaping @Sendable (URL) throws -> Data) {
        lock.withLock { self.responder = responder }
    }

    /// Runs after the request is recorded and before the file is returned,
    /// standing in for whatever happens while a real download is under way.
    func whileDownloading(_ hook: @escaping @Sendable () async -> Void) {
        lock.withLock { self.hook = hook }
    }

    /// Matching URLs never finish, like a server trickling its file a byte
    /// at a time, until the fetch is cancelled (#81).
    func stall(_ stalls: @escaping @Sendable (URL) -> Bool) {
        lock.withLock { self.stalls = stalls }
    }

    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?,
        to destination: URL
    ) async throws {
        let (responder, hook, stalls) = lock.withLock { () -> (@Sendable (URL) throws -> Data, (@Sendable () async -> Void)?, @Sendable (URL) -> Bool) in
            recorded.append(Request(
                url: url,
                credentials: credentials,
                followsRedirectsOffOrigin: followsRedirectsOffOrigin,
                allowsExpensiveNetwork: allowsExpensiveNetwork,
                maxBytes: maxBytes
            ))
            return (self.responder, self.hook, self.stalls)
        }
        if stalls(url) { try await Task.sleep(for: .seconds(3600)) }
        await hook?()
        let data = try responder(url)
        try data.write(to: destination)
    }
}

extension AttachmentFetching {
    /// Fetches to a file of its own, which the test deletes.
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?
    ) async throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "fetched-\(UUID().uuidString)")
        do {
            try await fetch(
                url,
                credentials: credentials,
                followsRedirectsOffOrigin: followsRedirectsOffOrigin,
                allowsExpensiveNetwork: allowsExpensiveNetwork,
                maxBytes: maxBytes,
                to: file
            )
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }
}

/// `AttachmentDownloader` against an in-memory store, a scratch folder and a
/// scripted fetcher (#10).
@MainActor
@Suite("Attachment downloader")
struct AttachmentDownloaderTests {

    let store: SwiftDataStore
    let credentials = EphemeralCredentialStore()
    let fetcher = FakeAttachmentFetcher()
    let files: AttachmentFiles
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot
    let clock = TestClock()
    let preferences = PreferencesBox()

    /// The test's "now", which a test moves past an expiry.
    @MainActor final class TestClock { var now = TestDate.reference }
    @MainActor final class PreferencesBox { var value = AttachmentPreferences() }

    init() async throws {
        store = try makeTestStore()
        let address = try NtfyServerURL("https://ntfy.example.com")
        server = try await store.addServer(address, authKind: .token, usesRelay: true)
        try credentials.save(.token("tk_reader"), for: address)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PondpingDownloader-\(UUID().uuidString)", directoryHint: .isDirectory)
        files = AttachmentFiles(root: root)
    }

    private func makeDownloader() -> AttachmentDownloader {
        let clock = clock
        let preferences = preferences
        return AttachmentDownloader(
            messages: store,
            subscriptions: store,
            credentials: credentials,
            files: files,
            fetcher: fetcher,
            preferences: { preferences.value },
            now: { clock.now }
        )
    }

    private func attachment(
        _ name: String = "a.png",
        url: String? = nil,
        size: Int64? = 1_000,
        expiresIn: TimeInterval? = 3 * 3_600
    ) -> NtfyAttachment {
        NtfyAttachment(
            name: name,
            type: "image/png",
            size: size,
            expires: expiresIn.map { TestDate.reference.addingTimeInterval($0) },
            url: url ?? "https://ntfy.example.com/file/\(name)"
        )
    }

    @discardableResult
    private func receive(_ id: String, _ attachment: NtfyAttachment) async throws -> MessageID {
        try await store.upsert([Sample.message(id, attachment: attachment)], subscriptionID: subscription.id, advancesSyncMarker: true)
        return MessageID(subscriptionID: subscription.id, ntfyID: id)
    }

    private func snapshot(_ id: MessageID) async throws -> MessageSnapshot {
        try #require(try await store.message(id: id))
    }

    // MARK: The acceptance case

    @Test("An attachment with a short server expiry is still viewable after it expires")
    func survivesExpiry() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment(expiresIn: 60))
        await downloader.downloadPending()

        let downloaded = try await snapshot(id)
        let path = try #require(downloaded.attachment?.localPath)
        let file = try #require(files.existingFile(for: path))
        #expect(try Data(contentsOf: file) == Data("file".utf8))

        // An hour later the server's copy has gone, and the server delivers
        // the message again (a catch-up, or the extension's poll).
        clock.now = TestDate.reference.addingTimeInterval(3_600)
        try await receive("a1", attachment(expiresIn: 60))

        let later = try await snapshot(id)
        #expect(later.attachment?.localPath == path)
        #expect(downloader.state(for: later, server: server) == .local(file))
        #expect(AttachmentSection.statusText(for: .local(file), attachment: try #require(later.attachment), origin: .server, now: clock.now)
                == "Kept on this device. The server's copy has expired.")
        #expect(try await store.allAwaitingAttachment(now: clock.now).isEmpty)
    }

    @Test("Without a local copy, an expired attachment says Expired and isn't fetched")
    func expiredWithoutCopy() async throws {
        preferences.value.policy = .never
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment(expiresIn: 60))
        clock.now = TestDate.reference.addingTimeInterval(3_600)

        await downloader.downloadPending()
        await downloader.download(id)

        #expect(fetcher.requests.isEmpty)
        #expect(downloader.state(for: try await snapshot(id), server: server) == .expired)
    }

    // MARK: Policy

    // THREAT-MODEL I24
    @Test("Server files download with the reader's credentials, under the policy's terms")
    func serverFiles() async throws {
        preferences.value = AttachmentPreferences(policy: .wifiOnly, sizeLimit: .mb5)
        let downloader = makeDownloader()
        try await receive("a1", attachment())
        await downloader.downloadPending()

        #expect(fetcher.requests == [FakeAttachmentFetcher.Request(
            url: URL(string: "https://ntfy.example.com/file/a.png")!,
            credentials: .token("tk_reader"),
            allowsExpensiveNetwork: false,
            maxBytes: 5_000_000
        )])
    }

    // THREAT-MODEL I14, I15, I24
    @Test("An external link waits for a tap, and then goes without the reader's credentials")
    func externalLinks() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("report.pdf", url: "https://cdn.example/report.pdf", size: nil, expiresIn: nil))

        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)
        #expect(downloader.state(for: try await snapshot(id), server: server) == .available(.external(host: "cdn.example")))

        await downloader.download(id)
        #expect(fetcher.requests.map(\.credentials) == [nil])
        // No size declared, so the hard ceiling (F-e6931625cc, #48).
        #expect(fetcher.requests.first?.maxBytes == AttachmentPolicy.hardCeiling)
        #expect(try await snapshot(id).attachment?.localPath != nil)
    }

    // THREAT-MODEL I16
    @Test("An attachment URL that isn't http or https is never fetched, even on a tap")
    func onlyWebURLs() async throws {
        let downloader = makeDownloader()
        let ids = [
            try await receive("f1", attachment("hosts", url: "file:///etc/hosts")),
            try await receive("f2", attachment("a.png", url: "ftp://ntfy.example.com/file/a.png")),
            try await receive("f3", attachment("a.png", url: "data:image/png;base64,AAAA")),
        ]

        await downloader.downloadPending()
        for id in ids { await downloader.download(id) }
        #expect(fetcher.requests.isEmpty)
    }

    // THREAT-MODEL I15, I24
    @Test("F-3ddd8f45bc: an automatic download from a server with no sign-in doesn't follow redirects off it")
    func f_3ddd8f45bc_automaticWithoutCredentialsStaysOnOrigin() async throws {
        let open = try await store.addServer(try NtfyServerURL("https://open.example"), authKind: .none, usesRelay: false)
        let topic = try await store.addSubscription(topic: "news", serverID: open.id)
        let attachment = attachment("a.png", url: "https://open.example/file/a.png")
        try await store.upsert([Sample.message("o1", attachment: attachment)], subscriptionID: topic.id, advancesSyncMarker: true)
        let downloader = makeDownloader()

        await downloader.downloadPending()
        let request = try #require(fetcher.requests.first)
        #expect(request.credentials == nil)
        #expect(!request.followsRedirectsOffOrigin)
    }

    // THREAT-MODEL I15
    @Test("F-3ddd8f45bc: only a tap without credentials may follow a redirect off the file's origin")
    func f_3ddd8f45bc_onlyAnAnonymousTapFollows() async throws {
        let downloader = makeDownloader()
        try await receive("own", attachment("own.png"))
        await downloader.downloadPending()
        let external = try await receive("ext", attachment("report.pdf", url: "https://cdn.example/report.pdf", size: nil, expiresIn: nil))
        await downloader.download(external)

        #expect(fetcher.requests.map(\.followsRedirectsOffOrigin) == [false, true])
        #expect(fetcher.requests.map(\.credentials) == [.token("tk_reader"), nil])
    }

    // THREAT-MODEL I14, I15
    @Test("F-454885ee7b: a publisher's URL on the server's origin but off its file route waits for a tap and gets no credentials")
    func f_454885ee7b_nonFileRouteOnServerOrigin() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("x.png", url: "https://ntfy.example.com/private/publish?message=pwned", size: nil, expiresIn: nil))

        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)

        await downloader.download(id)
        #expect(fetcher.requests.map(\.credentials) == [nil])
    }

    // THREAT-MODEL I14, I15
    @Test("X-bf05050bb9: a file on a port that can't be read isn't fetched by itself, and a tap sends no credentials (#121)")
    func x_bf05050bb9_unreadablePort() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("x.png", url: "https://ntfy.example.com:99999999999999999999/file/x.png"))

        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)

        await downloader.download(id)
        #expect(fetcher.requests.map(\.credentials) == [nil])
    }

    @Test(
        "F-e7743a9e61: a reported base-url on another host or scheme doesn't make its files the server's",
        arguments: ["https://other.example", "http://ntfy.example.com", "https://ntfy.example.com:8443"]
    )
    func f_e7743a9e61_reportedBaseURLIsNotACredentialOrigin(reported: String) async throws {
        // Written straight to the store, as a row from before #49 would be.
        try await store.setReportedBaseURL(reported, serverID: server.id)
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("a.png", url: "\(reported)/file/a.png"))

        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)

        await downloader.download(id)
        #expect(fetcher.requests.map(\.credentials) == [nil])
    }

    @Test("F-e7743a9e61: a reported base-url that spells the same origin differently still counts")
    func f_e7743a9e61_sameOriginSpellingCounts() async throws {
        try await store.setReportedBaseURL("https://NTFY.example.com:443/", serverID: server.id)
        let downloader = makeDownloader()
        try await receive("a1", attachment("a.png", url: "https://ntfy.example.com:443/file/a.png"))

        await downloader.downloadPending()
        #expect(fetcher.requests.map(\.credentials) == [.token("tk_reader")])
    }

    @Test("F-e6931625cc: a tapped external link that declares a small size is fetched under a cap near it")
    func f_e6931625cc_tapCapsAtDeclaredSize() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("tiny.txt", url: "https://cdn.example/endless", size: 20_000, expiresIn: nil))

        await downloader.download(id)
        #expect(fetcher.requests.first?.maxBytes == 1_020_000)
    }

    @Test("Never and an over-limit size skip the automatic download; a tap still fetches")
    func policySkips() async throws {
        preferences.value = AttachmentPreferences(policy: .always, sizeLimit: .mb5)
        let downloader = makeDownloader()
        let big = try await receive("big", attachment("big.png", size: 6_000_000))
        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)
        #expect(downloader.state(for: try await snapshot(big), server: server) == .available(.overSizeLimit))

        preferences.value.policy = .never
        try await receive("small", attachment("small.png"))
        await downloader.downloadPending()
        #expect(fetcher.requests.isEmpty)

        await downloader.download(big)
        #expect(fetcher.requests.count == 1)
        #expect(try await snapshot(big).attachment?.localPath != nil)
    }

    @Test("Loosening the policy downloads the backlog")
    func policyChange() async throws {
        preferences.value.policy = .never
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment())
        await downloader.downloadPending()
        #expect(try await snapshot(id).attachment?.localPath == nil)

        preferences.value.policy = .always
        await downloader.preferencesDidChange()
        #expect(try await snapshot(id).attachment?.localPath != nil)
    }

    // MARK: Failures

    @Test("A failed automatic download isn't retried by itself, but Try Again works")
    func failures() async throws {
        fetcher.respond { _ in throw AttachmentFetchError.httpFailure(status: 500) }
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment())

        await downloader.downloadPending()
        await downloader.downloadPending()
        #expect(fetcher.requests.count == 1)
        #expect(downloader.state(for: try await snapshot(id), server: server) == .failed("The server answered 500."))

        fetcher.respond { _ in Data("ok".utf8) }
        await downloader.download(id)
        #expect(fetcher.requests.count == 2)
        #expect(try await snapshot(id).attachment?.localPath != nil)
    }

    @Test("Waiting for Wi-Fi isn't a failure: the next sweep tries again")
    func waitingForWiFi() async throws {
        fetcher.respond { _ in throw AttachmentFetchError.waitingForWiFi }
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment())

        await downloader.downloadPending()
        #expect(downloader.state(for: try await snapshot(id), server: server) == .waitingForWiFi)

        fetcher.respond { _ in Data("ok".utf8) }
        await downloader.downloadPending()
        #expect(fetcher.requests.count == 2)
        #expect(try await snapshot(id).attachment?.localPath != nil)
    }

    /// Background refresh awaits the sweep, and iOS cancels it when the
    /// task's time is up (#33). The file under way must stay queued, not
    /// count as failed for the rest of the launch.
    @Test("Cancelling the caller stops the sweep and leaves its files queued")
    func cancellation() async throws {
        let downloader = makeDownloader()
        try await receive("a1", attachment("a.png"))
        try await receive("a2", attachment("b.png"))
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        fetcher.whileDownloading {
            signal.yield()
            try? await Task.sleep(for: .seconds(30))
        }
        fetcher.respond { _ in
            try Task.checkCancellation()
            return Data("ok".utf8)
        }

        let refresh = Task { await downloader.downloadPending() }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        refresh.cancel()
        await refresh.value

        #expect(fetcher.requests.count == 1)
        #expect(try await store.allAwaitingAttachment(now: clock.now).count == 2)

        // The next sweep (the app opened) fetches both, the cut-off one too.
        fetcher.whileDownloading {}
        await downloader.downloadPending()
        #expect(fetcher.requests.count == 3)
        #expect(try await store.allAwaitingAttachment(now: clock.now).isEmpty)
    }

    /// X-ed0ad5db3f (#70): sync asks for a sweep after every message, and
    /// each request used to be a task awaiting the running sweep, which a
    /// server can keep running as long as it likes. `requestSweep()` is
    /// synchronous, so it can't leave anything waiting; what's left to pin
    /// is that the requests made during a sweep still send it round once
    /// more, and only once.
    @Test("X-ed0ad5db3f: sweep requests during a running sweep leave nothing waiting and fold into one more pass")
    func x_ed0ad5db3f_requestsFoldIntoTheRunningSweep() async throws {
        let downloader = makeDownloader()
        try await receive("a1", attachment("a.png"))
        let (started, startedSignal) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseSignal) = AsyncStream.makeStream(of: Void.self)
        let fetches = LockedCounter()
        fetcher.whileDownloading {
            // Only the first download is held, as a trickling server would.
            guard fetches.next() == 0 else { return }
            startedSignal.yield()
            for await _ in release {}
        }

        downloader.requestSweep()
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()

        // A burst of streamed messages while the sweep is held, one with a
        // new attachment.
        try await receive("a2", attachment("b.png"))
        for _ in 0 ..< 500 { downloader.requestSweep() }
        releaseSignal.finish()

        // The second pass fetches a2 with no further call.
        var polls = 0
        while try await !store.allAwaitingAttachment(now: clock.now).isEmpty, polls < 400 {
            polls += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await store.allAwaitingAttachment(now: clock.now).isEmpty)
        #expect(fetcher.requests.map(\.url.lastPathComponent) == ["a.png", "b.png"])

        // The sweep has ended and cleared itself: the next request starts a
        // new one rather than marking a finished task.
        try await receive("a3", attachment("c.png"))
        await downloader.downloadPending()
        #expect(fetcher.requests.count == 3)
    }

    @Test("A download whose message changed attachment meanwhile is thrown away")
    func raceWithUpdate() async throws {
        let downloader = makeDownloader()
        let id = try await receive("a1", attachment("old.png"))
        let store = store
        let subscriptionID = subscription.id
        let replacement = attachment("new.png")
        fetcher.whileDownloading {
            _ = try? await store.upsert(
                [Sample.message("a1", attachment: replacement)],
                subscriptionID: subscriptionID,
                advancesSyncMarker: true
            )
        }

        await downloader.download(id)

        let stored = try await snapshot(id)
        #expect(stored.attachment?.url == replacement.url)
        #expect(stored.attachment?.localPath == nil)
        #expect(files.removeFiles(notIn: []) == 0, "the stale download was deleted")
    }

    // MARK: Slow servers (#81)

    // THREAT-MODEL I6b
    @Test("F-ba47405925: a server trickling its files doesn't hold up another server's automatic downloads",
          .timeLimit(.minutes(1)))
    func f_ba47405925_slowServerDoesNotStallSweep() async throws {
        let fastAddress = try NtfyServerURL("https://fast.example.com")
        let fast = try await store.addServer(fastAddress, authKind: .none, usesRelay: true)
        let news = try await store.addSubscription(topic: "news", serverID: fast.id)
        // The slow server's files are newer, so the sweep reaches them first.
        for (index, name) in ["s1.png", "s2.png", "s3.png"].enumerated() {
            try await store.upsert(
                [Sample.message(name, at: TestDate.reference.addingTimeInterval(Double(60 + index)), attachment: attachment(name))],
                subscriptionID: subscription.id, advancesSyncMarker: true
            )
        }
        let fastID = MessageID(subscriptionID: news.id, ntfyID: "f1")
        try await store.upsert(
            [Sample.message("f1", attachment: attachment("f1.png", url: "https://fast.example.com/file/f1.png"))],
            subscriptionID: news.id, advancesSyncMarker: true
        )
        fetcher.stall { $0.host() == "ntfy.example.com" }
        let clock = clock
        let preferences = preferences
        let downloader = AttachmentDownloader(
            messages: store,
            subscriptions: store,
            credentials: credentials,
            files: files,
            fetcher: fetcher,
            preferences: { preferences.value },
            now: { clock.now },
            automaticDeadline: { _ in .milliseconds(300) }
        )

        await downloader.downloadPending()

        #expect(try await snapshot(fastID).attachment?.localPath != nil)
        #expect(try #require(fetcher.requests.firstIndex { $0.url.host() == "fast.example.com" }) <= 1)
        let stalled = try await store.messages(matching: MessageQuery(scope: .subscription(subscription.id)))
            .filter { downloader.state(for: $0, server: server) == .failed(AttachmentDownloader.tooSlowDescription) }
        #expect(stalled.count == 3, "each had its own deadline")
    }

    @Test("F-ba47405925: an automatic download's deadline grows with its size, up to the session's half hour")
    func f_ba47405925_deadlineScales() {
        #expect(AttachmentDownloader.automaticDeadline(maxBytes: 0) == .seconds(60))
        #expect(AttachmentDownloader.automaticDeadline(maxBytes: 15 * 256 * 1024) == .seconds(75))
        #expect(AttachmentDownloader.automaticDeadline(maxBytes: AttachmentPolicy.hardCeiling) == .seconds(30 * 60))
    }

    // MARK: Removal

    @Test("Removing a subscription deletes its files, and the orphan sweep catches the rest")
    func removal() async throws {
        let downloader = makeDownloader()
        try await receive("a1", attachment("one.png"))
        try await receive("a2", attachment("two.png"))
        await downloader.downloadPending()
        #expect(try await store.attachmentLocalPaths().count == 2)

        // A file no row points to, as a crash between install and record
        // would leave.
        let stray = AttachmentFiles.relativePath(for: MessageID(subscriptionID: subscription.id, ntfyID: "stray"), name: "x.png", type: nil)
        let scratch = FileManager.default.temporaryDirectory.appending(path: "stray-\(UUID().uuidString)")
        try Data("x".utf8).write(to: scratch)
        let strayFile = try files.install(scratch, at: stray)
        try backdate(strayFile)

        await downloader.removeOrphans()
        #expect(files.existingFile(for: stray) == nil)
        #expect(try await store.attachmentLocalPaths().allSatisfy { files.existingFile(for: $0) != nil })

        downloader.removeFiles(try await store.deleteSubscription(id: subscription.id))
        await downloader.finishRemovals()
        #expect(files.removeFiles(notIn: []) == 0, "nothing left behind")
    }

    /// Dates a file before the orphan sweep's grace (#82).
    private func backdate(_ file: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(-2 * AttachmentDownloader.orphanGrace)],
            ofItemAtPath: file.path(percentEncoded: false)
        )
    }

    // MARK: The queue in pages (#82)

    // THREAT-MODEL G3
    @Test("F-b2f2aafcc4: the store reads the download queue a page at a time, light rows only, without overlap or gaps")
    func f_b2f2aafcc4_queuePages() async throws {
        let messages = (0..<250).map { index in
            Sample.message(
                "m\(index)",
                // Pairs share a time, so only the id orders them.
                at: TestDate.reference.addingTimeInterval(Double(index / 2)),
                body: String(repeating: "x", count: 4_000),
                attachment: attachment("m\(index).png", url: "https://elsewhere.example/m\(index).png")
            )
        }
        try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)

        var seen: [MessageID] = []
        var offset = 0
        while true {
            let page = try await store.messagesAwaitingAttachment(in: nil, now: clock.now, offset: offset, limit: 100)
            #expect(page.fetched <= 100)
            seen += page.items.map(\.id)
            guard page.fetched == 100 else { break }
            offset += page.fetched
        }
        #expect(seen.count == 250)
        #expect(Set(seen).count == 250)
        let times = try await store.allAwaitingAttachment(now: clock.now).map(\.time)
        #expect(times == times.sorted(by: >), "newest first")
    }

    @Test("F-b2f2aafcc4: a sweep finds the server's files across pages of external links that never leave the queue",
          .timeLimit(.minutes(1)))
    func f_b2f2aafcc4_sweepPagesPastExternalLinks() async throws {
        // Three pages: external links, with one of the server's files every
        // hundred rows. A recorded file leaves the queue, so a page that
        // didn't step back by it would skip the next page's first file.
        let count = 2 * AttachmentDownloader.sweepPageSize + 200
        let messages = (0..<count).map { index in
            let name = "m\(index).png"
            let url = index % 100 == 0 ? "https://ntfy.example.com/file/\(name)" : "https://elsewhere.example/\(name)"
            return Sample.message("m\(index)", at: TestDate.reference.addingTimeInterval(Double(-index)), attachment: attachment(name, url: url))
        }
        try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
        let downloader = makeDownloader()

        await downloader.downloadPending()

        let serverFiles = count / 100
        #expect(fetcher.requests.count == serverFiles, "only the server's files, each once")
        #expect(fetcher.requests.allSatisfy { $0.url.host() == "ntfy.example.com" })
        #expect(try await store.attachmentLocalPaths().count == serverFiles)
        #expect(try await store.allAwaitingAttachment(now: clock.now).count == count - serverFiles,
                "the external links stay queued for a tap")
    }

    // MARK: The orphan sweep and the extension (#82)

    @Test("X-1eaebd1f08: the orphan sweep leaves a file installed while it ran, and queues again a row whose file is gone")
    func x_1eaebd1f08_orphanSweepAndExtension() async throws {
        let downloader = makeDownloader()
        // The extension's file: installed, not yet recorded when the app
        // read the paths, so not in them.
        let pushed = try await receive("p1", attachment("pushed.png"))
        let pushedPath = AttachmentFiles.relativePath(for: pushed, name: "pushed.png", type: "image/png")
        let scratch = FileManager.default.temporaryDirectory.appending(path: "pushed-\(UUID().uuidString)")
        try Data("p".utf8).write(to: scratch)
        try files.install(scratch, at: pushedPath)

        // A row that kept the path of a file that's gone, as the old sweep
        // left one.
        let lost = try await receive("l1", attachment("lost.png"))
        let lostPath = AttachmentFiles.relativePath(for: lost, name: "lost.png", type: "image/png")
        try await store.setAttachmentLocalPath(lostPath, id: lost, attachmentURL: "https://ntfy.example.com/file/lost.png")

        await downloader.removeOrphans()

        #expect(files.existingFile(for: pushedPath) != nil, "the extension records it next")
        #expect(try await snapshot(lost).attachment?.localPath == nil)
        #expect(try await store.allAwaitingAttachment(now: clock.now).map(\.id).contains(lost))

        try await store.setAttachmentLocalPath(pushedPath, id: pushed, attachmentURL: "https://ntfy.example.com/file/pushed.png")
        await downloader.downloadPending()
        #expect(files.existingFile(for: try await snapshot(lost).attachment?.localPath) != nil, "fetched again")
        #expect(fetcher.requests.map(\.url.lastPathComponent) == ["lost.png"])
    }
}
