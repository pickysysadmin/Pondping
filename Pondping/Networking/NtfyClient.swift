//
//  NtfyClient.swift
//  Pondping
//

import Foundation

/// Where a poll or a stream starts (`since=`). Mirrors `parseSince` in the
/// server's `server.go`.
nonisolated enum NtfySince: Sendable, Hashable {
    /// Everything the server still has cached.
    case all
    /// Only the most recent cached message.
    case latest
    /// Nothing old: only what's published from now on. The default for a
    /// stream, and the server's default too.
    case none
    /// Everything after this message ID.
    case id(String)
    /// Everything published at or after this time (whole seconds).
    case time(Date)

    var queryValue: String {
        switch self {
        case .all: "all"
        case .latest: "latest"
        case .none: "none"
        case .id(let id): id
        case .time(let date): String(date.wholeUnixSeconds)
        }
    }
}

nonisolated extension Date {
    /// Whole seconds since 1970, clamped to `Int64`'s range, for writing a
    /// time back to a server (#46).
    ///
    /// Times come from the server as any `Int64` and become a `Double`-based
    /// `Date`, which rounds `Int64.max` up to 2^63. `Int64(Double)` traps on
    /// that, so an `open` event with such a time used to crash the app at the
    /// stream's next reconnect, and again at every foreground. Clamping keeps
    /// a nonsense time a nonsense `since=` for that server alone. The
    /// clamping is the general `init(clampingFloor:)` since #54.
    var wholeUnixSeconds: Int64 {
        Int64(clampingFloor: timeIntervalSince1970)
    }
}

/// Part of a poll's answer, handed over while the rest is still arriving
/// (#114).
nonisolated struct NtfyPollBatch: Sendable {
    /// Oldest first, `open` and `keepalive` left out.
    let messages: [NtfyMessage]
    /// ntfy said it left out the **oldest** messages (`X-Messages-Truncated`,
    /// #109). Since 2.28 it caps one answer at 10 MB a topic and keeps the
    /// newest. The same for every batch of an answer, since it's a header.
    /// Apart from `NtfyPollEnd.isTruncated`, which a caller carries on from:
    /// these can't be fetched by asking again.
    var droppedOldest = false
}

/// How a poll ended (#100).
nonisolated struct NtfyPollEnd: Sendable, Equatable {
    /// The response was cut at `NtfyClient.pollBodyLimit`, `maxPollLines` or
    /// `requestDeadline`, so the server has more after the last batch. A
    /// caller that treats a cut poll as the whole backlog, and then stores
    /// something newer from the stream, loses what's in between for good
    /// (F-92e9f27c9e).
    var isTruncated = false
}

/// Takes a poll's batches in order. The next one isn't decoded, and the
/// download pauses, until it returns. What it throws ends the poll.
typealias NtfyPollReceiver = @Sendable (NtfyPollBatch) async throws -> Void

/// Talks to one ntfy server: polls, single-message fetches, server info, and
/// one streaming connection (#3). `NtfySubscription` adds reconnects on top.
///
/// Dependency-free by decision (#20): `URLSession` and `Codable` only. The
/// request shapes follow ntfy-ios's `ApiService` (MIT, see
/// ACKNOWLEDGEMENTS.md), rewritten for async/await.
///
/// The session is injected so tests can route it through a stub
/// `URLProtocol`, and so the extension (#12) can pass one with a shorter
/// timeout.
nonisolated struct NtfyClient: Sendable {

    let server: NtfyServerURL
    let credentials: NtfyCredentials?
    let session: URLSession

    /// The stream's line cap, `maxLineBytes` everywhere but the
    /// hostile-server tests (#55). The stream reads a byte at a time, about
    /// 12 µs a byte in a Debug build (see `boundedData`), so proving the cap
    /// at 1 MiB took over ten seconds; the tests prove it at 4 KiB instead.
    var lineLimit = NtfyClient.maxLineBytes

    /// How many decoded lines `stream` holds for a consumer that hasn't
    /// taken them yet, `maxBufferedStreamLines` everywhere but the tests.
    var streamBufferLimit = NtfyClient.maxBufferedStreamLines

    /// `requestDeadline` everywhere but the hostile-server tests, which
    /// can't wait a minute for a trickle to be cut (#81).
    var requestDeadline = NtfyClient.requestDeadline

    /// A poll answers in one response. Thirty seconds is ntfy-ios's figure.
    static let pollTimeout: TimeInterval = 30

    /// The longest any request but the stream may take, start to finish
    /// (#81). `pollTimeout` only counts idle time, so a server trickling a
    /// byte at a time held catch-up, the outbox and the push check for every
    /// other server. A minute moves a whole 16 MB poll at about 2 Mbit/s, and
    /// a poll cut short keeps its complete lines, as at `pollBodyLimit`, so
    /// sync carries on from there.
    static let requestDeadline: Duration = .seconds(60)

    /// For a stream, `timeoutInterval` is an **idle** timeout: the longest
    /// `URLSession` waits for the next bytes, not the length of the whole
    /// request. ntfy sends a keepalive every 45 s by default
    /// (`keepalive-interval`), so twice that means a connection that has gone
    /// silent (a NAT that dropped it, or Wi-Fi that changed under it) fails
    /// with `URLError.timedOut` and is reconnected. No watchdog task needed.
    static let streamIdleTimeout: TimeInterval = 90

    /// A stream line longer than this isn't a message, it's a misbehaving
    /// server or something that isn't ntfy. ntfy's own message limit is 4 KB
    /// by default and attachments travel separately, so 1 MB leaves plenty of
    /// room for a server configured generously, while keeping memory bounded.
    static let maxLineBytes = 1 << 20

    /// The most decoded lines a stream holds before its consumer takes them
    /// (#70, F-8460456293). Sync stores one message at a time and, when a
    /// stream opens, waits for a catch-up poll first, while the socket is
    /// read as fast as the server writes. Unbounded, a server sending lines
    /// faster than that (or holding the catch-up open) grew memory until
    /// jetsam killed the app. At the line cap this is at most 64 MiB, and
    /// ntfy's own 4 KB messages make it about 256 KB. Past it the connection
    /// ends with `streamOverflow` and `NtfySubscription` reconnects from the
    /// last message sync took, so a burst costs a reconnect, not a message.
    static let maxBufferedStreamLines = 64

    /// The most of a poll downloaded (#48). It's never in memory whole (#114). ntfy caches 12 hours by
    /// default, and a busy topic's backlog at 4 KB a message plus its JSON is
    /// well under this. A poll past it isn't refused: its complete lines are
    /// kept and the partial last one dropped. The server sends oldest first,
    /// so what's kept is the start of the backlog, and `NtfyPollEnd.isTruncated`
    /// tells sync to carry on from its last event (#100) instead of failing
    /// the topic for good.
    static let pollBodyLimit = 16 << 20

    /// The most lines decoded from one poll (#105, F-3feba2da4d). 16 MiB can
    /// hold millions of `{}` lines, each a failed decode of its own. Twice what
    /// a topic keeps (#52), and a poll cut here is carried on from its last
    /// event like one cut at `pollBodyLimit`, so a long backlog loses nothing.
    static let maxPollLines = 20_000

    /// The most of a poll decoded at once (#114): this many messages, or the
    /// batch that passes this many bytes on the wire, whichever is first.
    /// Decoded JSON takes several times its size, and an endless supply of
    /// 1 MiB lines would otherwise make a batch of 500 MiB. The count is
    /// `SyncEngine.storeChunk`, what one store call takes.
    static let pollBatchMessages = 500
    static let pollBatchBytes = 512 << 10

    /// Two polls decode and store at a time, however many servers are
    /// answering (#114). The store takes one call at a time anyway, so more
    /// would only hold more batches in memory.
    static let pollWork = WorkLimit(2)

    /// The most of a poll by id read into memory (#105, X-932ea824b7). The
    /// extension has about 24 MB, and decoded JSON takes several times its
    /// size on the wire. Four times the most Pondping stores of a message
    /// (`StoredMessageLimits`). A longer one shows the generic text, and the
    /// app's next catch-up stores it.
    static let messageBodyLimit = 256 << 10

    /// The most lines looked through for the one message a response holds.
    static let maxSingleLines = 64

    /// A response that holds a published message or the server's config. The same as
    /// a stream line: anything longer isn't one (#48).
    static let singleBodyLimit = maxLineBytes

    /// A response only its status is read from: clear, delete and the
    /// account check. A little is read, so the connection can usually be
    /// reused, and anything past it is dropped unread (#48).
    static let discardedBodyLimit = 64 << 10

    /// Every server's requests and streams, for the app's whole run. Never
    /// `URLSession.shared`, which put credentials and messages in a cache
    /// file and sent one server's cookies to another under the same parent
    /// domain (#97). Timeouts are set on each request.
    static let sharedSession = URLSession.keepingNothing()

    init(server: NtfyServerURL, credentials: NtfyCredentials? = nil, session: URLSession = NtfyClient.sharedSession) {
        self.server = server
        self.credentials = credentials
        self.session = session
    }

    // MARK: Requests

    /// The cached messages for one or more topics since a marker
    /// (`GET <base>/<topics>/json?poll=1&since=…`). Used for catch-up on launch
    /// and on background refresh (#6, #13).
    ///
    /// They're handed to `receive` as they arrive, so a full-size answer never
    /// sits in memory (#114). It's called at least once, with no messages if
    /// there are none, unless this throws. A connection that drops part way
    /// throws after the batches before that were received: they're the start
    /// of the backlog, so a caller that stores them loses nothing.
    func poll(topics: [String], since: NtfySince = .all, receive: @escaping NtfyPollReceiver) async throws -> NtfyPollEnd {
        let url = try server.url(topics: topics, suffix: "json")
        let request = makeRequest(url, query: [("poll", "1"), ("since", since.queryValue)], timeout: Self.pollTimeout)
        return try await session.withBoundedChunks(
            for: request, limit: Self.pollBodyLimit, deadline: requestDeadline,
            followsRedirect: followsRedirect, checkResponse: Self.check
        ) { response, chunks in
            let droppedOldest = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Messages-Truncated") == "1"
            return try await Self.decodePoll(next: chunks.next, isTruncated: { chunks.isTruncated }) { messages in
                try await receive(NtfyPollBatch(messages: messages, droppedOldest: droppedOldest))
            }
        }
    }

    /// One message by ID (`GET <base>/<topic>/json?poll=1&id=…`), or nil if
    /// the server no longer has it. This is the call the Notification Service
    /// Extension makes when a push only carries a poll ID (#12).
    func message(id: String, topic: String) async throws -> NtfyMessage? {
        let url = try server.url(topics: [topic], suffix: "json")
        let data = try await fetch(url, query: [("poll", "1"), ("id", id)], limit: Self.messageBodyLimit)
        return try await Self.firstMessage(in: data) { $0.id == id && !$0.event.isControl }
    }

    /// `GET /v1/config`, or nil when the server doesn't have the endpoint (an
    /// older release, or something in front of ntfy that serves its own
    /// page). Failing to read it never blocks adding a server.
    func config() async throws -> NtfyServerConfig? {
        let url = server.url.appending(path: "v1/config")
        let data: Data
        do {
            data = try await fetch(url, query: [], limit: Self.singleBodyLimit)
        } catch NtfyError.httpFailure(let status) where status == 404 {
            return nil
        }
        return try? await Self.decode(NtfyServerConfig.self, from: data)
    }

    /// Checks the credentials with `GET /v1/account` (#6). It answers 200 for a
    /// valid login or an anonymous request, and 401 for credentials it
    /// refuses, which `check` turns into `.unauthorized`. The body (the
    /// account's settings) is read by nobody, so it isn't decoded.
    ///
    /// A 404 is a server too old to have the endpoint, which proves nothing
    /// either way, so it passes: the first poll will tell.
    func verifyCredentials() async throws {
        do {
            let request = makeRequest(server.url.appending(path: "v1/account"), query: [], timeout: Self.pollTimeout)
            _ = try await read(request, limit: Self.discardedBodyLimit, overflow: .truncate)
        } catch NtfyError.httpFailure(let status) where status == 404 {
            return
        }
    }

    /// The signed-in account's saved topics (`GET /v1/account`, #79), or
    /// nil when the server is too old to have the endpoint.
    ///
    /// The same request `verifyCredentials` makes for Test Connection, so the
    /// server learns nothing new from it; this one reads the body. It's read
    /// through the client's bounded, same-origin path like every other
    /// (`read`, `followsRedirect`), capped at a single response's size, and
    /// a body that isn't an account is `malformedResponse`. What the
    /// answer's entries may do is `NtfyAccount.topics(on:)`'s business.
    func account() async throws -> NtfyAccount? {
        let data: Data
        do {
            data = try await fetch(server.url.appending(path: "v1/account"), query: [], limit: Self.singleBodyLimit)
        } catch NtfyError.httpFailure(let status) where status == 404 {
            return nil
        }
        do {
            return try await Self.decode(NtfyAccount.self, from: data)
        } catch {
            throw NtfyError.malformedResponse("not an ntfy account")
        }
    }

    /// Tells the server a message was read (#28):
    /// `PUT <base>/<topic>/<sequence_id>/clear`. ntfy 2.16+ publishes a
    /// `message_clear` for the sequence, which the web app, the Android app
    /// and Pondping on the reader's other devices take as "read". It isn't
    /// forwarded upstream, so the relay never hears of it.
    ///
    /// It needs **write** access to the topic, so read-only credentials get a
    /// 403 (`.unauthorized`). A server older than 2.16 has no such route and
    /// answers 404. The sequence id is checked like a topic, because the
    /// server's route takes the same characters and a `/` would change the URL.
    func clear(topic: String, sequenceID: String) async throws {
        guard NtfyTopic.isValid(sequenceID) else { throw NtfyError.invalidTopic(sequenceID) }
        let url = try server.url(topics: [topic], suffix: sequenceID + "/clear")
        var request = makeRequest(url, query: [], timeout: Self.pollTimeout)
        request.httpMethod = "PUT"
        _ = try await read(request, limit: Self.discardedBodyLimit, overflow: .truncate)
    }

    /// Tells the server the reader deleted a message (#42):
    /// `DELETE <base>/<topic>/<sequence_id>`. ntfy 2.16+ publishes a
    /// `message_delete` for the sequence, which the web app, the Android app
    /// and Pondping on the reader's other devices act on by removing it. Like
    /// a clear, it's stored in the server's cache, so an offline device gets
    /// it on its next poll, and it isn't forwarded upstream.
    ///
    /// The route has the same wrappers as `clear` in the server's
    /// `server/server.go` (`limitRequestsWithTopic`, `authorizeTopicWrite`),
    /// so it answers the same way: 403 for read-only credentials, 404 or 405
    /// from a server older than 2.16.
    func delete(topic: String, sequenceID: String) async throws {
        guard NtfyTopic.isValid(sequenceID) else { throw NtfyError.invalidTopic(sequenceID) }
        let url = try server.url(topics: [topic], suffix: sequenceID)
        var request = makeRequest(url, query: [], timeout: Self.pollTimeout)
        request.httpMethod = "DELETE"
        _ = try await read(request, limit: Self.discardedBodyLimit, overflow: .truncate)
    }

    /// Publishes a plain-text message (`POST <base>/<topic>`) and returns the
    /// server's copy of it. The push health check (#13) publishes, to a
    /// throwaway topic of its own. The only other writes are `clear` (#28)
    /// and `delete` (#42).
    ///
    /// A server that refuses the write answers 403, which `check` turns into
    /// `.unauthorized`, the same as a refused read.
    @discardableResult
    func publish(topic: String, message: String, title: String? = nil, tags: [String] = []) async throws -> NtfyMessage? {
        let url = try server.url(topics: [topic])
        var request = makeRequest(url, query: [], timeout: Self.pollTimeout)
        request.httpMethod = "POST"
        request.httpBody = Data(message.utf8)
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let title { request.setValue(title, forHTTPHeaderField: "Title") }
        if !tags.isEmpty { request.setValue(tags.joined(separator: ","), forHTTPHeaderField: "Tags") }
        let data = try await read(request, limit: Self.singleBodyLimit, overflow: .fail).data
        return try await Self.firstMessage(in: data) { _ in true }
    }

    /// One streaming connection (`GET <base>/<topics>/json`), yielding every
    /// line, `open` and `keepalive` included, so the caller can see the
    /// connection is alive.
    ///
    /// The stream finishes with `NtfyError.streamEnded` when the server closes
    /// the connection cleanly, and throws whatever `URLSession` throws when
    /// it drops. It never reconnects. Cancelling the consuming task closes
    /// the connection.
    ///
    /// It holds at most `streamBufferLimit` lines the consumer hasn't taken.
    /// The line after that ends the stream with `NtfyError.streamOverflow`,
    /// once the consumer has taken the ones held (#70).
    func stream(topics: [String], since: NtfySince = .none) -> AsyncThrowingStream<NtfyMessage, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(streamBufferLimit)) { continuation in
            let task = Task {
                do {
                    let url = try server.url(topics: topics, suffix: "json")
                    var query: [(String, String)] = []
                    if since != .none { query.append(("since", since.queryValue)) }
                    let request = makeRequest(url, query: query, timeout: Self.streamIdleTimeout)
                    let redirects = SameOriginRedirectPolicy(origin: server.url, allowsHTTPSUpgrade: credentials == nil)
                    // network-rule: a stream keeps no body; each line is capped at 1 MiB below.
                    let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
                    do {
                        try Self.check(response)
                    } catch let refusal as RefusedResponse {
                        // A stream has no deadline, so this read gets one.
                        let body = try? await withDeadline(requestDeadline) {
                            var body = Data()
                            for try await byte in bytes {
                                body.append(byte)
                                if body.count >= refusal.limit { break }
                            }
                            return body
                        }
                        throw refusal.error(body ?? Data())
                    }

                    var line: [UInt8] = []
                    for try await byte in bytes {
                        if byte == 0x0A {
                            if let message = Self.decodeLine(line) {
                                try Self.hand(message, to: continuation)
                            }
                            line.removeAll(keepingCapacity: true)
                        } else {
                            line.append(byte)
                            guard line.count <= lineLimit else {
                                throw NtfyError.malformedResponse("a stream line exceeded \(lineLimit) bytes")
                            }
                        }
                    }
                    if let message = Self.decodeLine(line) {
                        try Self.hand(message, to: continuation)
                    }
                    continuation.finish(throwing: NtfyError.streamEnded)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Buffers one line for the stream's consumer, or throws
    /// `streamOverflow` when the buffer is full, which closes the connection
    /// (#70). Dropping the line and reading on would leave a gap the
    /// reconnect couldn't see.
    private static func hand(_ message: NtfyMessage, to continuation: AsyncThrowingStream<NtfyMessage, any Error>.Continuation) throws {
        if case .dropped = continuation.yield(message) {
            throw NtfyError.streamOverflow
        }
    }

    // MARK: Plumbing

    private func fetch(_ url: URL, query: [(String, String)], limit: Int) async throws -> Data {
        let request = makeRequest(url, query: query, timeout: Self.pollTimeout)
        return try await read(request, limit: limit, overflow: .fail).data
    }

    /// Every request that reads a body goes through here, so none can be
    /// read into memory without a cap (#48). The status is checked on the
    /// headers, before the body, and only a 403's is looked at (#145). An oversized body becomes the same
    /// `malformedResponse` the stream's line cap throws.
    private func read(_ request: URLRequest, limit: Int, overflow: BodyOverflow) async throws -> (data: Data, response: URLResponse, isTruncated: Bool) {
        do {
            return try await session.boundedData(
                for: request, limit: limit, overflow: overflow, deadline: requestDeadline,
                followsRedirect: followsRedirect, checkResponse: Self.check
            )
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw NtfyError.malformedResponse("the response exceeded \(limit) bytes")
        }
    }

    /// A redirect is followed only on the added address's origin, the house
    /// rule for a request that carries credentials (#55, #54), and since #69
    /// for every request.
    ///
    /// #50 left `NtfyClient` on URLSession's default, which follows anywhere.
    /// Checked on macOS 27 against two loopback ports: the system drops
    /// `Authorization` on a cross-origin redirect for 301, 302, 303, 307 and
    /// 308, so nothing leaked. But the answer from the other host was still
    /// read as the server's messages, and the safety rested on a system
    /// behaviour nothing here pinned. A refusal hands back the 3xx, which
    /// `check` makes a non-retryable `httpFailure`.
    ///
    /// Without credentials #55 still followed anywhere, so that an `http`
    /// address a server upgrades to `https` kept working. That let a server
    /// point the app's polls and stream, and the extension's poll-by-ID, at
    /// any host, one on the reader's LAN included, with no tap (F-6232a3b47f;
    /// W5, I8). Now only that upgrade, on the same host and port, is followed
    /// off the origin. With credentials it isn't: the system would drop
    /// `Authorization` on it anyway, and the 401 that followed would read as
    /// a wrong password rather than a redirect.
    private var followsRedirect: @Sendable (URLRequest) -> Bool {
        let origin = server.url
        let upgrades = credentials == nil
        return { SameOriginRedirect.allows($0.url, from: origin, upgradingToHTTPS: upgrades) }
    }

    func makeRequest(_ url: URL, query: [(String, String)], timeout: TimeInterval) -> URLRequest {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        var request = URLRequest(url: components.url!, timeoutInterval: timeout)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-ndjson, application/json", forHTTPHeaderField: "Accept")
        if let credentials {
            request.setValue(credentials.authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Sent to the user's own server only. It names the app and its version
    /// and nothing about the device, and helps an admin read their logs.
    static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "Pondping/\(version)"
    }()

    /// The most of a 403's body read, to tell why (#145). ntfy's is a few
    /// hundred bytes; the terms' address in it is the admin's to choose.
    static let refusalBodyLimit = 4 << 10

    /// ntfy's code for "accept the terms of service first" (2.41+,
    /// `errHTTPForbiddenTermsNotAccepted` in its `server/errors.go`).
    private static let termsNotAcceptedCode = 40303

    /// Why a 403 was sent. Only the code is read: the answer's words and link
    /// are the server's to choose, and never shown or opened (#54). Anything
    /// that isn't ntfy's error, or was cut off, is an ordinary 403.
    private static func forbidden(_ body: Data) -> NtfyError {
        struct Refusal: Decodable { let code: Int }
        let code = try? JSONDecoder().decode(Refusal.self, from: body).code
        return code == termsNotAcceptedCode ? .termsNotAccepted : .unauthorized(status: 403)
    }

    private static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw NtfyError.malformedResponse("not an HTTP response")
        }
        switch http.statusCode {
        case 200..<300: return
        case 401: throw NtfyError.unauthorized(status: 401)
        case 403: throw RefusedResponse(limit: refusalBodyLimit) { forbidden($0) }
        default: throw NtfyError.httpFailure(status: http.statusCode)
        }
    }

    // MARK: Decoding

    // Everything here that takes a whole body is `@concurrent` (#105): a plain
    // `async` function runs on its caller's actor, and sync is on the main one.

    /// Decodes a poll's newline-delimited JSON as `next` delivers it,
    /// **skipping** lines that don't decode, and stops after `maxLines` or when
    /// cancelled, so `withDeadline` covers the decode too (F-3feba2da4d).
    ///
    /// Skipping is deliberate. A caller resumes from the last ID it saw, so a
    /// line that fails the whole response would fail every retry too, and
    /// one bad message would stop the topic syncing for good. `NtfyMessage`
    /// already tolerates unknown fields and events, so a line that still fails
    /// is genuinely broken.
    ///
    /// - Parameter isTruncated: asked once `next` has returned nil. True drops
    ///   the unfinished last line, so it can't be mistaken for a message; the
    ///   next poll fetches it whole.
    @concurrent
    static func decodePoll(
        next: @Sendable () async throws -> Data?,
        isTruncated: @Sendable () -> Bool = { false },
        maxLines: Int = maxPollLines,
        limit: WorkLimit = pollWork,
        receive: @Sendable ([NtfyMessage]) async throws -> Void
    ) async throws -> NtfyPollEnd {
        var decoder = PollDecoder(maxLines: maxLines)
        var hasDelivered = false
        while !decoder.hasMore, let chunk = try await next() {
            // Taken for each chunk that has arrived, not for the poll.
            try await limit.run {
                var offset = 0
                while try decoder.fillBatch(from: chunk, at: &offset) {
                    try await receive(decoder.takeBatch())
                    hasDelivered = true
                }
            }
        }
        try Task.checkCancellation()
        let wasCut = decoder.hasMore || isTruncated()
        if !wasCut { decoder.endLine() }
        let last = decoder.takeBatch()
        if !last.isEmpty || !hasDelivered { try await limit.run { try await receive(last) } }
        return NtfyPollEnd(isTruncated: wasCut)
    }

    /// Splits a poll into lines across its chunks and decodes them, a batch at
    /// a time (#114). Holds one unfinished line, of at most `maxLineBytes`.
    private struct PollDecoder {
        let maxLines: Int
        /// The line limit was reached and the body goes on.
        private(set) var hasMore = false

        private var batch: [NtfyMessage] = []
        private var batchBytes = 0
        private var line = Data()
        /// The line is longer than a stream would take, so what's left of it
        /// is passed over. It still counts.
        private var isLineTooLong = false
        /// Blank and bad lines included.
        private var lineCount = 0

        init(maxLines: Int) { self.maxLines = maxLines }

        /// Decodes `chunk` from `offset` on. Returns true when a batch is
        /// full, and false when it needs the next chunk.
        mutating func fillBatch(from chunk: Data, at offset: inout Int) throws -> Bool {
            try chunk.withUnsafeBytes { bytes in
                while offset < bytes.count {
                    guard lineCount < maxLines else {
                        hasMore = true
                        return false
                    }
                    try Task.checkCancellation()
                    let rest = UnsafeRawBufferPointer(rebasing: bytes[offset...])
                    // `memchr`, not `firstIndex(of:)`: a Debug build takes
                    // seconds over 16 MB of the latter.
                    let newline = memchr(rest.baseAddress!, 0x0A, rest.count).map {
                        rest.baseAddress!.distance(to: UnsafeRawPointer($0))
                    }
                    append(UnsafeRawBufferPointer(rebasing: rest[..<(newline ?? rest.count)]))
                    guard let newline else {
                        offset = bytes.count
                        return false
                    }
                    offset += newline + 1
                    endLine()
                    if batch.count >= pollBatchMessages || batchBytes >= pollBatchBytes { return true }
                }
                return false
            }
        }

        private mutating func append(_ bytes: UnsafeRawBufferPointer) {
            guard !isLineTooLong else { return }
            guard line.count + bytes.count <= maxLineBytes else {
                isLineTooLong = true
                line = Data()
                return
            }
            guard let start = bytes.baseAddress else { return }
            line.append(start.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        }

        mutating func endLine() {
            if let message = decodeLine(line), !message.event.isControl {
                batch.append(message)
                batchBytes += line.count
            }
            line.removeAll(keepingCapacity: true)
            isLineTooLong = false
            lineCount += 1
        }

        mutating func takeBatch() -> [NtfyMessage] {
            defer {
                batch = []
                batchBytes = 0
            }
            return batch
        }
    }

    /// The first message that `matches`. Nothing after it is decoded.
    @concurrent
    static func firstMessage(
        in body: Data,
        where matches: @Sendable (NtfyMessage) -> Bool
    ) async throws -> NtfyMessage? {
        var found: NtfyMessage?
        _ = try visitLines(of: body, atMost: maxSingleLines) { line in
            found = decodeLine(line).flatMap { matches($0) ? $0 : nil }
            return found == nil
        }
        return found
    }

    @concurrent
    private static func decode<Value: Decodable & Sendable>(_ type: Value.Type, from body: Data) async throws -> Value {
        try JSONDecoder().decode(type, from: body)
    }

    /// Calls `visit` with each line until it returns false. Blank lines count
    /// towards `limit`, and a line longer than the stream would take isn't
    /// visited: decoding can't be cancelled part way through one.
    ///
    /// - Returns: whether lines were left at the limit.
    private static func visitLines(
        of body: Data,
        atMost limit: Int,
        _ visit: (Slice<UnsafeRawBufferPointer>) -> Bool
    ) throws -> Bool {
        try body.withUnsafeBytes { bytes in
            var start = bytes.startIndex
            var count = 0
            while start < bytes.endIndex {
                guard count < limit else { return true }
                try Task.checkCancellation()
                let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.endIndex
                if end - start <= maxLineBytes, !visit(bytes[start..<end]) { return false }
                start = end + 1
                count += 1
            }
            return false
        }
    }

    private static func decodeLine<Bytes: Collection<UInt8>>(_ line: Bytes) -> NtfyMessage? {
        let data = Data(line)
        guard data.contains(where: { $0 != 0x20 && $0 != 0x0D && $0 != 0x09 }) else { return nil }
        return try? JSONDecoder().decode(NtfyMessage.self, from: data)
    }
}
