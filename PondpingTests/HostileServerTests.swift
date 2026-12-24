//
//  HostileServerTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// A server, relay or publisher that sends something abusive: Pondping must
/// not crash, hang, run out of memory, or send credentials somewhere it
/// shouldn't (#55). This pins the fixes from #46, #48, #49 and #50, and the
/// house rule from #54 (`docs/notes/33-hostile-servers.md`), so a later change
/// can't undo one unnoticed.
///
/// Many cases were already pinned next to the code they fixed, and stay there
/// rather than being copied. This suite holds the cases that had no test, and
/// the ones that only make sense end to end (decode → store → `since=`). The
/// note lists where every case lives. Tests are named after the audit finding
/// they pin where there is one.
///
/// Serialized, because `StubURLProtocol`'s state is static. Bodies are served
/// in chunks, as a network delivers them, and kept small where a limit can be
/// lowered, so the whole suite runs in about a second.
@Suite("Hostile servers", .serialized)
struct HostileServerTests {

    private let server = try! NtfyServerURL("https://ntfy.example.com")

    init() { StubURLProtocol.reset() }

    private func makeClient(_ credentials: NtfyCredentials? = nil) -> NtfyClient {
        NtfyClient(server: server, credentials: credentials, session: StubURLProtocol.makeSession())
    }

    /// `count` bytes of `byte` in `size`-byte chunks.
    nonisolated private static func flood(_ count: Int, of byte: UInt8 = 0x78, size: Int = 16 << 10) -> [Data] {
        stride(from: 0, to: count, by: size).map { Data(repeating: byte, count: min(size, count - $0)) }
    }

    nonisolated private static func line(_ json: String) -> Data {
        Data(json.utf8 + [0x0A])
    }

    // MARK: - Huge bodies (#48)
    //
    // Poll, single message, /v1/config, clear, delete, the account check and
    // publish: `NtfyClientTests` (`f_fece639150_*`, `x_539e099878_*`).
    // Downloads: `AttachmentFetcherTests` (the size cap while reading) and
    // `AttachmentPolicyTests` (`f_e6931625cc_*`: the tap limit, the 1 GB
    // ceiling and the 30-minute timeout).

    // THREAT-MODEL G4
    @Test("F-8d2fa7f753: a confirmed http action whose host answers 4 MB reads 64 KB and reports the status")
    func f_8d2fa7f753_actionHugeBody() async throws {
        let chunks = Self.flood(4 << 20)
        StubURLProtocol.install { _ in StubExchange(chunks: chunks) }
        let action = try JSONDecoder().decode(
            NtfyAction.self, from: Data(#"{"action":"http","label":"Open door","url":"https://hooks.example/run"}"#.utf8)
        )

        let status = await MessageDetailView.sendHTTPAction(try #require(HTTPActionRequest(action)), session: StubURLProtocol.makeSession())

        #expect(status == "Open door: done.")
        #expect(StubURLProtocol.requests.map(\.method) == ["POST"])
    }

    // THREAT-MODEL I3
    @Test("A stream line past the cap ends the stream with an error, after delivering what came before it")
    func streamLineCap() async throws {
        let open = Fixture.line("ntfy-event-open")
        let chunks = [open] + Self.flood(64 << 10, size: 1_024)
        StubURLProtocol.install { _ in .stream(chunks) }
        var client = makeClient()
        client.lineLimit = 4_096

        var received: [NtfyMessage] = []
        var failure: (any Error)?
        do {
            for try await message in client.stream(topics: ["alerts"]) { received.append(message) }
        } catch {
            failure = error
        }
        #expect(failure as? NtfyError == .malformedResponse("a stream line exceeded 4096 bytes"))
        #expect(received.map(\.event) == [.open])
        #expect(makeClient().lineLimit == NtfyClient.maxLineBytes)
        #expect(NtfyClient.maxLineBytes == 1 << 20)
    }

    // MARK: - Floods (#70)
    //
    // The subscription reconnecting from the last message taken, losing
    // none: `NtfySubscriptionTests` (`f_8460456293_*`). The sweep requests
    // that left a task each: `AttachmentDownloaderTests`
    // (`x_ed0ad5db3f_*`). The Darwin signal's reloads: `CoalescedReloadTests`
    // (`f_8bc93b04f3_*`).

    // THREAT-MODEL I3
    @Test("F-8460456293: a stream holds at most its buffer limit for a consumer that isn't taking lines, then ends")
    func f_8460456293_streamBufferIsBounded() async throws {
        let lines = (1 ... 200).map {
            Self.line(#"{"id":"m\#($0)","time":1700000100,"event":"message","topic":"alerts","message":"x"}"#)
        }
        StubURLProtocol.install { _ in .stream(lines, then: .timedOut) }
        var client = makeClient()
        client.streamBufferLimit = 4
        #expect(makeClient().streamBufferLimit == NtfyClient.maxBufferedStreamLines)

        let stream = client.stream(topics: ["alerts"])
        var iterator = stream.makeAsyncIterator()
        // A consumer busy elsewhere, as sync is during its catch-up.
        try await Task.sleep(for: .milliseconds(300))
        var received: [String] = []
        do {
            while let message = try await iterator.next() { received.append(message.id) }
            Issue.record("the stream should have ended with an overflow")
        } catch {
            #expect(error as? NtfyError == .streamOverflow)
        }
        #expect(received == ["m1", "m2", "m3", "m4"])
        #expect(StubURLProtocol.requests.count == 1)
    }

    // MARK: - Slow answers (#81)
    //
    // A held-open exchange stands in for a server trickling a byte at a time:
    // the idle timeout never fires, so only the wall-clock deadline ends it.
    // The time limit turns a regression into a failure instead of a hang.
    // Catch-up, the outbox, the push check and the attachment sweep are pinned
    // in their own suites (`f_a865219ce5_*`, `f_975d6dd6ed_*`, `x_910520f363_*`,
    // `f_ba47405925_*`).

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: a bounded read that must arrive whole times out at its deadline", .timeLimit(.minutes(1)))
    func f_a865219ce5_boundedReadFails() async throws {
        StubURLProtocol.install { _ in StubExchange(chunks: [Data("{".utf8)], holdsOpen: true) }
        let request = URLRequest(url: URL(string: "https://ntfy.example.com/v1/config")!)
        let started = ContinuousClock.now

        await #expect(throws: URLError(.timedOut)) {
            try await StubURLProtocol.makeSession().boundedData(
                for: request, limit: 1_024, overflow: .fail, deadline: .milliseconds(300)
            )
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: a truncating read keeps what arrived by its deadline", .timeLimit(.minutes(1)))
    func f_a865219ce5_boundedReadTruncates() async throws {
        // With a Content-Type, as ntfy sends: without one URLSession holds
        // the response back for 512 bytes to sniff the type, and a read cut
        // off before then has no status to keep, so it times out instead.
        StubURLProtocol.install { _ in
            StubExchange(status: 200, headers: ["Content-Type": "application/json"], chunks: [Data("abc".utf8)], holdsOpen: true)
        }
        let request = URLRequest(url: URL(string: "https://ntfy.example.com/alerts")!)

        let result = try await StubURLProtocol.makeSession().boundedData(
            for: request, limit: 1_024, overflow: .truncate, deadline: .milliseconds(300)
        )

        #expect(result.data == Data("abc".utf8))
        #expect(result.isTruncated)
        #expect((result.response as? HTTPURLResponse)?.statusCode == 200, "the status is all a clear needs")
    }

    // THREAT-MODEL I6b
    @Test("F-a865219ce5: a poll trickled past the deadline keeps its complete lines", .timeLimit(.minutes(1)))
    func f_a865219ce5_pollKeepsCompleteLines() async throws {
        let first = Self.line(#"{"id":"m1","time":1700000000,"event":"message","topic":"alerts","message":"one"}"#)
        let second = Self.line(#"{"id":"m2","time":1700000001,"event":"message","topic":"alerts","message":"two"}"#)
        StubURLProtocol.install { _ in
            StubExchange(
                headers: ["Content-Type": "application/x-ndjson; charset=utf-8"],
                chunks: [first, second, Data(#"{"id":"m3","ti"#.utf8)],
                holdsOpen: true
            )
        }
        var client = makeClient()
        client.requestDeadline = .milliseconds(300)

        let poll = try await client.poll(topics: ["alerts"], since: .all)

        #expect(poll.messages.map(\.id) == ["m1", "m2"])
        #expect(poll.isTruncated, "sync has to know there's more (#100, F-92e9f27c9e)")
    }

    // THREAT-MODEL I6g
    @Test("A poll hands over its messages while the rest is still to come (#114)", .timeLimit(.minutes(1)))
    func pollDeliversBeforeItEnds() async throws {
        let lines = (0..<NtfyClient.pollBatchMessages + 1).map {
            Self.line(#"{"id":"m\#($0)","time":1700000000,"event":"message","topic":"alerts"}"#)
        }
        StubURLProtocol.install { _ in
            StubExchange(headers: ["Content-Type": "application/x-ndjson"], chunks: lines, holdsOpen: true)
        }
        struct Enough: Error {}

        // The answer never ends, so a poll that waits for all of it gets here
        // at the deadline, with one message more.
        var limited = makeClient()
        limited.requestDeadline = .seconds(5)
        let client = limited
        await #expect(throws: Enough.self) {
            _ = try await client.poll(topics: ["alerts"], since: .all) { batch in
                #expect(batch.messages.count == NtfyClient.pollBatchMessages)
                throw Enough()
            }
        }
    }

    // THREAT-MODEL I6g
    @Test("The download pauses while the consumer is busy, and loses nothing (#114)", .timeLimit(.minutes(1)))
    func chunksPause() async throws {
        let size = BoundedChunkReader.pauseAt * 8
        let chunks = Self.flood(size)
        // Held open: the stub ignores the pause, and a finished task has no
        // state left to look at.
        StubURLProtocol.install { _ in
            StubExchange(headers: ["Content-Type": "text/plain"], chunks: chunks, holdsOpen: true)
        }
        let session = StubURLProtocol.makeSession()

        let (wasPaused, total) = try await session.withBoundedChunks(
            for: URLRequest(url: URL(string: "https://ntfy.example.com/alerts")!),
            limit: size, deadline: .seconds(30), followsRedirect: { _ in false }, checkResponse: { _ in }
        ) { _, reader in
            var wasPaused = false
            for _ in 0..<200 where !wasPaused {
                wasPaused = await session.allTasks.first?.state == .suspended
                try await Task.sleep(for: .milliseconds(10))
            }
            var total = 0
            while total < size, let chunk = try await reader.next() { total += chunk.count }
            return (wasPaused, total)
        }
        #expect(wasPaused)
        #expect(total == size)
    }

    // THREAT-MODEL I6b
    @Test("X-910520f363: a publish whose answer never finishes times out", .timeLimit(.minutes(1)))
    func x_910520f363_publishTimesOut() async throws {
        StubURLProtocol.install { _ in StubExchange(chunks: [Data(#"{"id":"#.utf8)], holdsOpen: true) }
        var client = makeClient()
        client.requestDeadline = .milliseconds(300)

        await #expect(throws: URLError(.timedOut)) {
            _ = try await client.publish(topic: "pondping-check-x", message: "check")
        }
    }

    // MARK: - Bad numbers (#46)
    //
    // `Retry-After` as NaN, ±infinity, ±1e30, empty and garbage: through
    // `PushRegistrarTests` (`F-090cf8c398 / F-6e2248da43`). `open` time near
    // `Int64.max`: `NtfySubscriptionTests` (X-41f8b4cc49). The helpers
    // themselves: `NetworkNumbersTests`.

    // THREAT-MODEL G4
    @Test("X-41f8b4cc49: an open event's time near Int64.min reconnects with a clamped since=, not a crash")
    func x_41f8b4cc49_openTimeNearInt64Min() async throws {
        let open = Self.line(#"{"id":"o","time":-9223372036854775808,"event":"open","topic":"alerts"}"#)
        let message = Self.line(#"{"id":"m1","time":1700000100,"event":"message","topic":"alerts","message":"m1"}"#)
        StubURLProtocol.installSequence([.stream([open]), .stream([open, message])])

        var subscription = NtfySubscription(client: makeClient(), topics: ["alerts"], since: .none)
        subscription.sleep = { _ in }
        for await event in subscription.events() {
            if case .message = event { break }
        }

        let requests = StubURLProtocol.requests
        try #require(requests.count >= 2)
        #expect(requests[1].queryValue("since") == "-9223372036854775808")
    }

    // THREAT-MODEL G4
    /// Every number a message carries, at the edges of its type, read by a
    /// poll and taken all the way through: the store, its `since=` marker,
    /// pruning and the per-topic cap, the list's day groups and time, the
    /// attachment decision, and encoding back to the wire format (which the
    /// extension does). A `time` no `Int64` holds (`1e30`, a string) drops
    /// that one message, since decoding skips a line that fails. An
    /// attachment that fails costs only the attachment, not the message.
    @Test("Extreme times, expiries, priorities and sizes decode, store and display without a trap")
    func extremeMessageNumbers() async throws {
        let lines = [
            #"{"id":"late","time":9223372036854775807,"expires":9223372036854775807,"event":"message","topic":"alerts","message":"x","priority":9223372036854775807,"attachment":{"name":"a","size":9223372036854775807,"expires":9223372036854775807,"url":"https://ntfy.example.com/file/a"}}"#,
            #"{"id":"early","time":-9223372036854775808,"expires":-9223372036854775808,"event":"message","topic":"alerts","message":"x","priority":-9223372036854775808,"attachment":{"name":"b","size":-9223372036854775808,"expires":-9223372036854775808,"url":"https://ntfy.example.com/file/b"}}"#,
            #"{"id":"float","time":1e30,"event":"message","topic":"alerts","message":"x"}"#,
            #"{"id":"bigsize","time":1700000000,"event":"message","topic":"alerts","message":"x","attachment":{"name":"c","size":1e300,"url":"https://ntfy.example.com/file/c"}}"#,
            #"{"id":"text","time":"nan","event":"message","topic":"alerts","message":"x"}"#,
            #"{"id":"plain","time":1700000000,"event":"message","topic":"alerts","message":"x"}"#,
        ]
        let body = Data(lines.joined(separator: "\n").utf8)
        StubURLProtocol.install { _ in .ok(body) }

        let polled = try await makeClient().poll(topics: ["alerts"]).messages
        #expect(polled.map(\.id) == ["late", "early", "bigsize", "plain"])
        #expect(polled.first { $0.id == "bigsize" }?.attachment == nil)
        for message in polled { _ = try JSONEncoder().encode(message) }

        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(polled, subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(try await store.lastMessageID(for: subscription.id) == "late")

        let stored = try await store.messages(matching: MessageQuery(scope: .subscription(subscription.id)))
        #expect(Set(stored.map(\.ntfyID)) == ["late", "early", "bigsize", "plain"])
        #expect(stored.allSatisfy { (1...5).contains($0.priority) })

        // The list: day groups and the row's time.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let groups = MessageGrouping.groups(for: stored.map { MessageRow($0) }, now: TestDate.reference, calendar: calendar)
        #expect(groups.flatMap(\.rows).count == 4)
        for message in stored { _ = message.time.formatted(date: .omitted, time: .shortened) }

        // The attachment decision, automatic and tapped.
        for message in stored {
            guard let attachment = message.attachment else { continue }
            _ = attachment.size?.formatted(.byteCount(style: .file))
            for tapped in [false, true] {
                _ = AttachmentPolicy.decide(
                    attachment, hasLocalCopy: false, origin: .server, preferences: AttachmentPreferences(),
                    topic: message.subscriptionID, storage: .unlimited, now: TestDate.reference, isUserInitiated: tapped
                )
            }
        }
        #expect(AttachmentPolicy.tapLimit(declaredSize: .max) == AttachmentPolicy.hardCeiling)
        #expect(AttachmentPolicy.tapLimit(declaredSize: .min) == AttachmentPolicy.hardCeiling)

        // Pruning and the cap compare times, and must survive both ends.
        _ = try await store.prune(RetentionRules(messages: .oneWeek, keepsUnread: false, messagesPerTopic: 1), now: TestDate.reference)
        let kept = try await store.messages(matching: MessageQuery(scope: .subscription(subscription.id)))
        #expect(kept.map(\.ntfyID) == ["late"], "the far-future one is newest; the cap keeps it alone")
    }

    // MARK: - Cross-host redirects (#50)
    //
    // Automatic downloads with and without credentials, and a tap with them:
    // `AttachmentFetcherTests` (`f_a5c5535d99_*`, `credentialsRefuseOtherHost`)
    // and the flag each caller passes, `AttachmentDownloaderTests` and
    // `PushAttachmentLoaderTests` (`f_3ddd8f45bc_*`). The action's rule on its
    // own: `MessageTextTests` and `NtfyClientTests` (`f_c4924de193_*`).

    // THREAT-MODEL I19
    @Test("F-c4924de193: a confirmed http action redirected to a LAN host isn't followed, and says where it pointed")
    func f_c4924de193_actionRedirectEndToEnd() async throws {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "http://192.168.1.1/apply.cgi")!, status: 307), .ok("ran")])
        let action = try JSONDecoder().decode(
            NtfyAction.self,
            from: Data(#"{"action":"http","label":"Open door","url":"https://hooks.example/run","body":"open=1"}"#.utf8)
        )

        let status = await MessageDetailView.sendHTTPAction(try #require(HTTPActionRequest(action)), session: StubURLProtocol.makeSession())

        #expect(status == "Open door: the server redirected to http://192.168.1.1, which Pondping didn't follow.")
        #expect(StubURLProtocol.requests.map(\.url.host) == ["hooks.example"])
    }

    // THREAT-MODEL G4, I6
    /// #50 left `NtfyClient` on URLSession's default. The system drops
    /// `Authorization` across origins (checked on macOS 27), but the other
    /// host's answer was read as the server's, so #55 applied the house rule.
    /// The stub copies every header onto the redirected request, so it can't
    /// show what the system strips. These pin that the redirect isn't followed.
    @Test("A request with credentials isn't redirected off the server: poll, single message and config")
    func credentialedRedirectRefused() async throws {
        let client = makeClient(.token("tk_secret"))
        for target in ["https://evil.example/alerts/json", "http://ntfy.example.com/alerts/json", "https://ntfy.example.com:8443/alerts/json"] {
            let redirect = StubExchange.redirect(to: URL(string: target)!)
            StubURLProtocol.install { request in
                request.url.absoluteString.hasPrefix("https://ntfy.example.com/") ? redirect : .ok(Fixture.line("ntfy-message-full"))
            }
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.poll(topics: ["alerts"])
            }
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.message(id: "sPs71M8A2T", topic: "backups")
            }
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.config()
            }
            #expect(StubURLProtocol.requests.count == 3, "one request each, none to \(target)")
            #expect(!NtfyError.httpFailure(status: 302).isRetryable)
        }
    }

    // THREAT-MODEL G4, I6
    @Test("A stream with credentials isn't redirected off the server")
    func credentialedStreamRedirectRefused() async throws {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://evil.example/alerts/json")!), .stream([Fixture.line("ntfy-event-open")])])
        await #expect(throws: NtfyError.httpFailure(status: 302)) {
            for try await _ in makeClient(.basic(username: "u", password: "p")).stream(topics: ["alerts"]) {}
        }
        #expect(StubURLProtocol.requests.map(\.url.host) == ["ntfy.example.com"])
    }

    // THREAT-MODEL G4
    @Test("Redirects on the server's own origin are followed, with credentials or without")
    func redirectsStillFollowed() async throws {
        for credentials in [NtfyCredentials.token("tk_secret"), nil] {
            StubURLProtocol.installSequence([.redirect(to: URL(string: "https://NTFY.example.com:443/moved/json")!), .ok(Fixture.line("ntfy-message-full"))])
            #expect(try await makeClient(credentials).poll(topics: ["alerts"]).messages.count == 1)
            #expect(StubURLProtocol.requests.map(\.url.path) == ["/alerts/json", "/moved/json"])
        }
    }

    // THREAT-MODEL G4, I8
    /// #55 still followed redirects anywhere without credentials, so a server
    /// could aim the app's polls and stream, and the extension's poll-by-ID,
    /// at a LAN host with no tap, and its answer was filed as the server's.
    @Test("F-6232a3b47f: a request without credentials isn't redirected off the server: poll, single message, config and stream")
    func f_6232a3b47f_redirectRefusedWithoutCredentials() async throws {
        let client = makeClient()
        let targets = [
            "http://192.168.1.1/apply.cgi", "https://evil.example/alerts/json",
            "http://ntfy.example.com/alerts/json", "https://ntfy.example.com:8443/alerts/json",
        ]
        for target in targets {
            let redirect = StubExchange.redirect(to: URL(string: target)!)
            StubURLProtocol.install { request in
                request.url.absoluteString.hasPrefix("https://ntfy.example.com/") ? redirect : .ok(Fixture.line("ntfy-message-full"))
            }
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.poll(topics: ["alerts"])
            }
            // The extension's poll-by-ID (I8): it fetches from the stored server only.
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.message(id: "sPs71M8A2T", topic: "backups")
            }
            await #expect(throws: NtfyError.httpFailure(status: 302), "\(target)") {
                try await client.config()
            }
            #expect(StubURLProtocol.requests.count == 3, "one request each, none to \(target)")
        }

        StubURLProtocol.installSequence([.redirect(to: URL(string: "http://192.168.1.1/alerts/json")!), .stream([Fixture.line("ntfy-event-open")])])
        await #expect(throws: NtfyError.httpFailure(status: 302)) {
            for try await _ in client.stream(topics: ["alerts"]) {}
        }
        #expect(StubURLProtocol.requests.map(\.url.host) == ["ntfy.example.com"])
    }

    // THREAT-MODEL G4
    /// The one redirect off the origin still followed without credentials:
    /// an `http` address the server upgrades to `https` on its own host.
    @Test("F-6232a3b47f: an http server's upgrade to https on its own host is still followed, and nothing else off it")
    func f_6232a3b47f_httpsUpgrade() async throws {
        let plain = try NtfyServerURL("http://ntfy.lan")
        let client = NtfyClient(server: plain, credentials: nil, session: StubURLProtocol.makeSession())
        for target in ["https://ntfy.lan/alerts/json", "https://NTFY.lan.:443/alerts/json"] {
            StubURLProtocol.installSequence([.redirect(to: URL(string: target)!, status: 301), .ok(Fixture.line("ntfy-message-full"))])
            #expect(try await client.poll(topics: ["alerts"]).messages.count == 1, "\(target)")
            #expect(StubURLProtocol.requests.map(\.url.scheme) == ["http", "https"])
        }
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://ntfy.lan/alerts/json")!, status: 301), .stream([Fixture.line("ntfy-message-full")])])
        var streamed = 0
        do {
            for try await _ in client.stream(topics: ["alerts"]) { streamed += 1 }
        } catch {
            #expect(error as? NtfyError == .streamEnded)
        }
        #expect(streamed == 1)
        #expect(StubURLProtocol.requests.map(\.url.scheme) == ["http", "https"])

        let origin = URL(string: "http://ntfy.lan")!
        let refused = [
            "https://evil.example/alerts/json",   // another host
            "https://ntfy.lan:8443/alerts/json",  // another port
            "https://ntfy.lan.evil.example/x",    // a suffix isn't the host
            "ftp://ntfy.lan/alerts/json",
        ]
        for target in refused {
            #expect(!SameOriginRedirect.allows(URL(string: target), from: origin, upgradingToHTTPS: true), "\(target)")
        }
        let explicit = URL(string: "http://ntfy.lan:8080")!
        #expect(SameOriginRedirect.allows(URL(string: "https://ntfy.lan:8080/x"), from: explicit, upgradingToHTTPS: true))
        #expect(!SameOriginRedirect.allows(URL(string: "https://ntfy.lan/x"), from: explicit, upgradingToHTTPS: true))
        #expect(!SameOriginRedirect.allows(URL(string: "http://ntfy.example.com/x"), from: URL(string: "https://ntfy.example.com")!, upgradingToHTTPS: true), "never a downgrade")
        #expect(!SameOriginRedirect.allows(URL(string: "https://ntfy.lan/x"), from: origin, upgradingToHTTPS: false))

        // With credentials the upgrade is refused too: the system would drop
        // `Authorization`, and the 401 would read as a wrong password.
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://ntfy.lan/alerts/json")!, status: 301), .ok(Fixture.line("ntfy-message-full"))])
        let signedIn = NtfyClient(server: plain, credentials: .token("tk_secret"), session: StubURLProtocol.makeSession())
        await #expect(throws: NtfyError.httpFailure(status: 301)) {
            try await signedIn.poll(topics: ["alerts"])
        }
    }

    // THREAT-MODEL G4
    /// Registration goes out with no tap, and a 307 or 308 resends the
    /// method and body, so a relay could aim the device's PUT or DELETE at
    /// any host, a LAN one included.
    @Test("X-2a4bfee8b0: a relay's registration PUT and DELETE aren't redirected off the relay")
    func x_2a4bfee8b0_relayRedirectRefused() async throws {
        let relay = RelayClient(baseURL: URL(string: "https://relay.example.com")!, session: StubURLProtocol.makeSession())
        let registration = RelayRegistration(token: "ab12", platform: .ios, env: .sandbox, hashes: [])
        for status in [307, 308] {
            let redirect = StubExchange.redirect(to: URL(string: "http://192.168.1.1/cgi-bin/reset")!, status: status)
            StubURLProtocol.install { request in request.url.host == "relay.example.com" ? redirect : .status(204) }
            await #expect(throws: RelayError.rejected(status: status, code: nil)) {
                try await relay.register(registration)
            }
            await #expect(throws: RelayError.rejected(status: status, code: nil)) {
                try await relay.unregister(token: "ab12")
            }
            #expect(StubURLProtocol.requests.map(\.url.host) == ["relay.example.com", "relay.example.com"])
            #expect(StubURLProtocol.requests.map(\.method) == ["PUT", "DELETE"])
        }

        // On the relay's own origin a redirect is still followed.
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://relay.example.com/v2/registrations")!, status: 308), .status(204)])
        try await relay.register(registration)
        #expect(StubURLProtocol.requests.map(\.url.path) == ["/v1/registrations", "/v2/registrations"])
    }

    // THREAT-MODEL G4
    @Test("X-2a4bfee8b0: a bounded read given no redirect rule stays on the request's origin")
    func x_2a4bfee8b0_boundedReadDefault() async throws {
        let session = StubURLProtocol.makeSession()
        let request = URLRequest(url: URL(string: "https://ntfy.example.com/x")!)

        StubURLProtocol.installSequence([.redirect(to: URL(string: "http://192.168.1.1/x")!, status: 307), .ok("lan")])
        let refused = try await session.boundedData(for: request, limit: 1_024, overflow: .truncate, deadline: .seconds(30))
        #expect((refused.response as? HTTPURLResponse)?.statusCode == 307)
        #expect(StubURLProtocol.requests.map(\.url.host) == ["ntfy.example.com"])

        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://ntfy.example.com/y")!, status: 307), .ok("same")])
        let followed = try await session.boundedData(for: request, limit: 1_024, overflow: .truncate, deadline: .seconds(30))
        #expect(followed.data == Data("same".utf8))
    }

    // MARK: - Reported base_url (#49)
    //
    // Acceptance on its own: `NtfyServerTests` (`acceptedBaseURL`,
    // `hashIgnoresOtherOrigin`); not stored when adding a server:
    // `SubscriptionManagerTests` (`f_3cda03bf8d_*`).

    // THREAT-MODEL G4, I6
    @Test("F-3cda03bf8d: a config naming another origin changes neither where credentials go nor the topic hash")
    func f_3cda03bf8d_reportedBaseURLEndToEnd() async throws {
        let client = makeClient(.token("tk_secret"))
        for reported in ["https://evil.example", "http://ntfy.example.com", "https://ntfy.example.com:8443"] {
            StubURLProtocol.install { request in
                request.path == "/v1/config" ? .ok(#"{"base_url":"\#(reported)"}"#) : .ok(Fixture.line("ntfy-message-full"))
            }
            let config = try await client.config()
            #expect(config?.baseURL == reported)
            #expect(NtfyServer.acceptedBaseURL(config?.baseURL, addedAs: server) == nil, "\(reported)")
            #expect(NtfyServer(baseURL: server, config: config).hashBaseURL == "https://ntfy.example.com", "\(reported)")

            _ = try await client.poll(topics: ["alerts"])
            for request in StubURLProtocol.requests {
                #expect(request.url.host == "ntfy.example.com" && request.url.scheme == "https" && request.url.port == nil)
                #expect(request.authorization == "Bearer tk_secret")
            }
        }
    }
}
