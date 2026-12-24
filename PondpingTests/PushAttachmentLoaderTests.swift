//
//  PushAttachmentLoaderTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// What the Notification Service Extension downloads (#33): every type on the
/// reader's own server, under the reader's policy, capped at 5 MB. Driven
/// against an in-memory store, a scratch folder and a scripted fetcher, as
/// `AttachmentDownloaderTests` does.
@MainActor
@Suite("Push attachment loader")
struct PushAttachmentLoaderTests {

    let store: SwiftDataStore
    let credentials = EphemeralCredentialStore()
    let fetcher = FakeAttachmentFetcher()
    let files: AttachmentFiles
    let server: ServerSnapshot
    let subscription: SubscriptionSnapshot

    init() async throws {
        store = try makeTestStore()
        let address = try NtfyServerURL("https://ntfy.example.com")
        server = try await store.addServer(address, authKind: .token, usesRelay: true)
        try credentials.save(.token("tk_reader"), for: address)
        subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PondpingPushLoader-\(UUID().uuidString)", directoryHint: .isDirectory)
        files = AttachmentFiles(root: root)
    }

    private func loader(_ preferences: AttachmentPreferences = AttachmentPreferences()) -> PushAttachmentLoader {
        PushAttachmentLoader(files: files, fetcher: fetcher, credentials: credentials, messages: store, preferences: preferences, retention: RetentionRules())
    }

    private func attachment(
        _ name: String,
        type: String?,
        size: Int64? = 9_000,
        expiresIn: TimeInterval = 3 * 3_600,
        host: String = "ntfy.example.com"
    ) -> NtfyAttachment {
        NtfyAttachment(
            name: name,
            type: type,
            size: size,
            expires: TestDate.reference.addingTimeInterval(expiresIn),
            url: "https://\(host)/file/\(name)"
        )
    }

    /// Stores the message as the extension's `PushHandler` does, and reads
    /// it back.
    private func receive(_ id: String, _ attachment: NtfyAttachment) async throws -> MessageSnapshot {
        try await store.upsert([Sample.message(id, attachment: attachment)], subscriptionID: subscription.id, advancesSyncMarker: false)
        return try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: id)))
    }

    private func stored(_ message: MessageSnapshot) async throws -> MessageSnapshot {
        try #require(try await store.message(id: message.id))
    }

    // MARK: The bug

    @Test("A text file is kept when it's pushed, so it outlives the server's copy")
    func keepsTextFile() async throws {
        let message = try await receive("t1", attachment("e9ce147a.txt", type: "text/plain; charset=utf-8"))
        let file = try #require(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference))

        #expect(try Data(contentsOf: file) == Data("file".utf8))
        let kept = try await stored(message)
        #expect(kept.attachment?.localPath != nil)
        // Six hours later the server's copy has gone, and the app has nothing
        // left to fetch: the detail shows the kept file, not Expired.
        let morning = TestDate.reference.addingTimeInterval(6 * 3_600)
        #expect(try await store.allAwaitingAttachment(now: morning).isEmpty)
        #expect(!PushAttachmentLoader.showsInNotification(try #require(kept.attachment)))
    }

    @Test("Files of any type, or none, are kept; only images go on the notification")
    func everyType() async throws {
        let cases: [(String, String?, Bool)] = [
            ("photo.png", "image/png", true),
            ("photo.JPG", "IMAGE/JPEG", true),
            ("report.pdf", "application/pdf", false),
            ("backup.log", nil, false),
        ]
        for (index, (name, type, showsInNotification)) in cases.enumerated() {
            let message = try await receive("m\(index)", attachment(name, type: type))
            #expect(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference) != nil, "\(name)")
            let kept = try #require(try await stored(message).attachment)
            #expect(kept.localPath != nil, "\(name)")
            #expect(PushAttachmentLoader.showsInNotification(kept) == showsInNotification, "\(name)")
        }
        #expect(fetcher.requests.count == cases.count)
    }

    // MARK: The policy still applies

    @Test("The reader's credentials go with the request, on the policy's network terms")
    func credentialsAndNetwork() async throws {
        let message = try await receive("t1", attachment("a.txt", type: "text/plain"))
        _ = await loader(AttachmentPreferences(policy: .wifiOnly, sizeLimit: .mb15)).load(message, server: server, isRepeatedPush: false, now: TestDate.reference)

        let request = try #require(fetcher.requests.first)
        #expect(request.credentials == .token("tk_reader"))
        #expect(request.allowsExpensiveNetwork == false)
        #expect(request.maxBytes == AttachmentSizeLimit.mb5.bytes)
        // Nobody tapped: a redirect can't take it off the server (F-3ddd8f45bc, #50).
        #expect(!request.followsRedirectsOffOrigin)
    }

    // THREAT-MODEL I16
    @Test("The cap is the reader's or 5 MB, whichever is smaller")
    func cap() {
        let file = AttachmentSnapshot(name: "a.zip", type: "application/zip", size: nil, expires: nil,
                                      url: "https://ntfy.example.com/file/a.zip", localPath: nil)
        for limit in AttachmentSizeLimit.allCases {
            let decision = PushAttachmentLoader.decide(
                file, origin: .server, preferences: AttachmentPreferences(policy: .always, sizeLimit: limit),
                topic: UUID(), storage: .unlimited, now: TestDate.reference, isAgedOut: false
            )
            let expected = min(limit.bytes ?? .max, AttachmentSizeLimit.mb5.bytes ?? .max)
            #expect(decision == .download(allowsExpensiveNetwork: true, maxBytes: expected), "\(limit)")
        }
    }

    // THREAT-MODEL I14
    @Test("Nothing is fetched over the cap, from another host, under Never, or after expiry")
    func skips() async throws {
        let over = try await receive("big", attachment("big.log", type: "text/plain", size: 6_000_000))
        let external = try await receive("ext", attachment("x.txt", type: "text/plain", host: "files.elsewhere.example"))
        let expired = try await receive("old", attachment("old.txt", type: "text/plain", expiresIn: -60))
        let never = try await receive("nev", attachment("n.txt", type: "text/plain"))

        for message in [over, external, expired] {
            #expect(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference) == nil)
        }
        #expect(await loader(AttachmentPreferences(policy: .never, sizeLimit: .mb15))
            .load(never, server: server, isRepeatedPush: false, now: TestDate.reference) == nil)
        #expect(fetcher.requests.isEmpty)

        // Over the extension's cap but under the reader's: still the app's,
        // whose sweep picks it up.
        #expect(try await store.allAwaitingAttachment(now: TestDate.reference).contains { $0.id == over.id })
    }

    // THREAT-MODEL I14, I15
    @Test("F-454885ee7b: the extension doesn't fetch a URL on the server's origin that isn't its file route")
    func f_454885ee7b_nonFileRouteOnServerOrigin() async throws {
        let publish = NtfyAttachment(
            name: "x.txt", type: "text/plain", size: nil,
            expires: TestDate.reference.addingTimeInterval(3_600),
            url: "https://ntfy.example.com/private/publish?message=pwned"
        )
        let message = try await receive("p1", publish)

        #expect(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference) == nil)
        #expect(fetcher.requests.isEmpty)
    }

    // THREAT-MODEL I14, I15
    @Test("X-bf05050bb9: the extension doesn't fetch a file on a port that can't be read (#121)")
    func x_bf05050bb9_unreadablePort() async throws {
        let message = try await receive("p1", attachment("x.txt", type: "text/plain", host: "ntfy.example.com:99999999999999999999"))
        #expect(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference) == nil)
        #expect(fetcher.requests.isEmpty)
    }

    // THREAT-MODEL I15
    @Test("F-00248ae3c6: the extension doesn't fetch from, or send credentials to, a host only the reported base-url names")
    func f_00248ae3c6_reportedBaseURLIsNotACredentialOrigin() async throws {
        // Written straight to the store, as a row from before #49 would be.
        try await store.setReportedBaseURL("https://files.elsewhere.example", serverID: server.id)
        let hostile = try #require(try await store.server(id: server.id))
        let message = try await receive("t1", attachment("x.txt", type: "text/plain", host: "files.elsewhere.example"))

        #expect(await loader().load(message, server: hostile, isRepeatedPush: false, now: TestDate.reference) == nil)
        #expect(fetcher.requests.isEmpty)
    }

    @Test("A file that's already kept isn't fetched again")
    func alreadyKept() async throws {
        let message = try await receive("t1", attachment("a.txt", type: "text/plain"))
        let first = try #require(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference))
        let again = try #require(await loader().load(try await stored(message), server: server, isRepeatedPush: false, now: TestDate.reference))
        #expect(again == first)
        #expect(fetcher.requests.count == 1)
    }

    @Test("A failed download leaves the file queued for the app")
    func failureLeavesItQueued() async throws {
        fetcher.respond { _ in throw AttachmentFetchError.httpFailure(status: 500) }
        let message = try await receive("t1", attachment("a.txt", type: "text/plain"))
        #expect(await loader().load(message, server: server, isRepeatedPush: false, now: TestDate.reference) == nil)
        #expect(try await store.allAwaitingAttachment(now: TestDate.reference).map(\.id) == [message.id])
    }
}
