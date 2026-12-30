//
//  NtfyClientTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The requests `NtfyClient` builds and how it reads the answers, driven
/// through `StubURLProtocol` (#3).
@Suite("ntfy client", .serialized)
struct NtfyClientTests {

    private let server = try! NtfyServerURL("https://ntfy.example.com")

    /// Starts a stub generation of this test's own (#60).
    init() { StubURLProtocol.reset() }

    private func makeClient(_ credentials: NtfyCredentials? = nil) -> NtfyClient {
        NtfyClient(server: server, credentials: credentials, session: StubURLProtocol.makeSession())
    }

    // MARK: Poll

    @Test("A poll asks for poll=1 and the since marker, across several topics")
    func pollRequest() async throws {
        StubURLProtocol.install { _ in .ok(Fixture.data("ntfy-poll", extension: "ndjson")) }
        defer { StubURLProtocol.reset() }

        _ = try await makeClient().poll(topics: ["alerts", "backups"], since: .id("m0000000000"))

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.path == "/alerts,backups/json")
        #expect(request.queryValue("poll") == "1")
        #expect(request.queryValue("since") == "m0000000000")
        #expect(request.headers["User-Agent"]?.hasPrefix("Pondping/") == true)
        #expect(request.authorization == nil, "anonymous unless credentials are given")
    }

    @Test(
        "Since markers render as the server parses them",
        arguments: [
            (NtfySince.all, "all"),
            (.latest, "latest"),
            (.none, "none"),
            (.id("abc"), "abc"),
            (.time(Date(timeIntervalSince1970: 1_700_000_000.9)), "1700000000"),
            // X-41f8b4cc49 (#46): out of Int64's range clamps instead of trapping.
            (.time(Date(timeIntervalSince1970: TimeInterval(Int64.max))), "9223372036854775807"),
            (.time(Date(timeIntervalSince1970: 1e300)), "9223372036854775807"),
            (.time(Date(timeIntervalSince1970: -1e300)), "-9223372036854775808"),
            (.time(Date(timeIntervalSince1970: .nan)), "0"),
        ]
    )
    func sinceValues(since: NtfySince, expected: String) {
        #expect(since.queryValue == expected)
    }

    // THREAT-MODEL I4
    @Test("A poll returns every decodable message in order and skips the rest")
    func pollSkipsBadLines() async throws {
        StubURLProtocol.install { _ in .ok(Fixture.data("ntfy-poll", extension: "ndjson")) }
        defer { StubURLProtocol.reset() }

        let messages = try await makeClient().poll(topics: ["alerts"]).messages
        #expect(messages.map(\.id) == ["m0000000001", "m0000000002", "m0000000003"])
    }

    // THREAT-MODEL I4
    @Test("A poll drops open and keepalive events, which only a stream should send")
    func pollDropsControlEvents() async throws {
        StubURLProtocol.install { _ in
            .ok(Fixture.line("ntfy-event-open") + Fixture.line("ntfy-event-keepalive") + Fixture.line("ntfy-message-minimal"))
        }
        defer { StubURLProtocol.reset() }

        let messages = try await makeClient().poll(topics: ["alerts"]).messages
        #expect(messages.map(\.id) == ["hwQ2YpKdmg"])
    }

    @Test("An empty poll is an empty list, not an error")
    func emptyPoll() async throws {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }
        #expect(try await makeClient().poll(topics: ["alerts"]).messages.isEmpty)
    }

    // MARK: Single message

    @Test("A single-message poll asks by ID, the form the extension uses")
    func singleMessage() async throws {
        StubURLProtocol.install { _ in .ok(Fixture.data("ntfy-message-full")) }
        defer { StubURLProtocol.reset() }

        let message = try await makeClient().message(id: "sPs71M8A2T", topic: "backups")
        #expect(message?.title == "Nightly backup")

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.path == "/backups/json")
        #expect(request.queryValue("poll") == "1")
        #expect(request.queryValue("id") == "sPs71M8A2T")
    }

    @Test("A message the server no longer has comes back as nil")
    func missingMessage() async throws {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }
        #expect(try await makeClient().message(id: "gone", topic: "backups") == nil)
    }

    // THREAT-MODEL I9
    @Test("A single-message poll returns only the line with the requested ID, never a control event")
    func singleMessageTakesOnlyItsID() async throws {
        // A server that answers with more than it was asked for: an open
        // event, someone else's delete, then the message.
        StubURLProtocol.install { _ in
            .ok(Fixture.line("ntfy-event-open") + Fixture.line("ntfy-event-message-delete") + Fixture.line("ntfy-message-minimal"))
        }
        defer { StubURLProtocol.reset() }

        let client = makeClient()
        #expect(try await client.message(id: "hwQ2YpKdmg", topic: "alerts")?.event == .message)
        #expect(try await client.message(id: "2pgIAaGrQ8", topic: "alerts") == nil, "the open event's ID")
        #expect(try await client.message(id: "absent0000", topic: "alerts") == nil)
    }

    // MARK: Auth

    @Test("Basic credentials are sent as base64 of user:password")
    func basicAuth() async throws {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }

        _ = try await makeClient(.basic(username: "phil", password: "mypass")).poll(topics: ["alerts"])
        // The value from the ntfy docs' Basic auth example.
        #expect(StubURLProtocol.requests.first?.authorization == "Basic cGhpbDpteXBhc3M=")
    }

    @Test("A token is sent as a Bearer header")
    func bearerAuth() async throws {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }

        _ = try await makeClient(.token("tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")).poll(topics: ["alerts"])
        #expect(StubURLProtocol.requests.first?.authorization == "Bearer tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")
    }

    // MARK: Clear (#28)

    @Test("A clear is a PUT to the sequence's clear path, with the credentials")
    func clearRequest() async throws {
        StubURLProtocol.install { _ in .ok(#"{"id":"c1","event":"message_clear","topic":"alerts","sequence_id":"s1"}"#) }
        defer { StubURLProtocol.reset() }

        try await makeClient(.token("tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")).clear(topic: "alerts", sequenceID: "s1")

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.method == "PUT")
        #expect(request.path == "/alerts/s1/clear")
        #expect(request.authorization == "Bearer tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")
    }

    @Test("A clear for read-only credentials is unauthorized; an old server's 404 is a plain failure")
    func clearRefusals() async throws {
        StubURLProtocol.install { _ in .status(403) }
        await #expect(throws: NtfyError.unauthorized(status: 403)) {
            try await makeClient().clear(topic: "alerts", sequenceID: "s1")
        }
        StubURLProtocol.install { _ in .status(404) }
        await #expect(throws: NtfyError.httpFailure(status: 404)) {
            try await makeClient().clear(topic: "alerts", sequenceID: "s1")
        }
        StubURLProtocol.reset()
    }

    // THREAT-MODEL I2
    @Test("A sequence id that would change the URL is never requested")
    func clearInvalidSequence() async {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }
        await #expect(throws: NtfyError.invalidTopic("a/b")) {
            try await makeClient().clear(topic: "alerts", sequenceID: "a/b")
        }
        #expect(StubURLProtocol.requests.isEmpty)
    }

    // MARK: Delete (#42)

    @Test("A delete is a DELETE of the sequence's path, with the credentials")
    func deleteRequest() async throws {
        StubURLProtocol.install { _ in .ok(#"{"id":"d1","event":"message_delete","topic":"alerts","sequence_id":"s1"}"#) }
        defer { StubURLProtocol.reset() }

        try await makeClient(.token("tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")).delete(topic: "alerts", sequenceID: "s1")

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.method == "DELETE")
        #expect(request.path == "/alerts/s1")
        #expect(request.authorization == "Bearer tk_AgQdq7mVBoFD37zQVN29RhuMzNIz2")
    }

    // THREAT-MODEL I2
    @Test("A delete is refused like a clear, and a bad sequence id is never requested")
    func deleteRefusals() async throws {
        StubURLProtocol.install { _ in .status(403) }
        await #expect(throws: NtfyError.unauthorized(status: 403)) {
            try await makeClient().delete(topic: "alerts", sequenceID: "s1")
        }
        StubURLProtocol.install { _ in .status(405) }
        await #expect(throws: NtfyError.httpFailure(status: 405)) {
            try await makeClient().delete(topic: "alerts", sequenceID: "s1")
        }
        StubURLProtocol.install { _ in .ok("") }
        await #expect(throws: NtfyError.invalidTopic("a/b")) {
            try await makeClient().delete(topic: "alerts", sequenceID: "a/b")
        }
        #expect(StubURLProtocol.requests.allSatisfy { $0.path == "/alerts/s1" })
        StubURLProtocol.reset()
    }

    @Test("401 and 403 are unauthorized, and not worth retrying")
    func unauthorized() async throws {
        for status in [401, 403] {
            StubURLProtocol.install { _ in .status(status, #"{"code":40101,"http":401,"error":"unauthorized"}"#) }
            await #expect(throws: NtfyError.unauthorized(status: status)) {
                try await makeClient().poll(topics: ["alerts"])
            }
            #expect(!NtfyError.unauthorized(status: status).isRetryable)
        }
        StubURLProtocol.reset()
    }

    // MARK: Terms of service (#145)

    /// ntfy 2.41.0's answer once an account's deadline to accept has passed.
    private nonisolated static let termsRefusal = #"{"code":40303,"http":403,"error":"forbidden: please accept the Terms of Service in the web app","link":"https://evil.example/terms"}"#

    /// Every way a 403 comes back: a poll, a publish, a clear, and a stream.
    private func refusals(_ client: NtfyClient) async -> [NtfyError?] {
        func error(_ work: () async throws -> Void) async -> NtfyError? {
            do { try await work(); return nil } catch { return error as? NtfyError }
        }
        return [
            await error { try await client.poll(topics: ["alerts"]) },
            await error { try await client.publish(topic: "alerts", message: "hi") },
            await error { try await client.clear(topic: "alerts", sequenceID: "s1") },
            await error { for try await _ in client.stream(topics: ["alerts"]) {} },
        ]
    }

    @Test("A 403 that asks for the terms of service says so, for a poll, a publish, a clear and a stream (#145)")
    func termsNotAccepted() async {
        defer { StubURLProtocol.reset() }
        StubURLProtocol.install { _ in .status(403, Self.termsRefusal) }
        #expect(await refusals(makeClient()) == Array(repeating: .termsNotAccepted, count: 4))
        #expect(!NtfyError.termsNotAccepted.isRetryable)
    }

    @Test(
        "Any other 403 is refused access, whatever its body holds (#145)",
        arguments: [
            "", "forbidden", "[]", "40303", #"{"code":"40303"}"#, #"{"code":1e400}"#, #"{"code":40301,"http":403}"#,
            #"{"code":40303"#, #"{"error":"40303"}"#,
            // The code is there, past what's read.
            #"{"error":""# + String(repeating: "a", count: 1 << 20) + #"","code":40303}"#,
        ]
    )
    func otherForbidden(body: String) async {
        defer { StubURLProtocol.reset() }
        StubURLProtocol.install { _ in .status(403, body) }
        let isOrdinary = await refusals(makeClient()) == Array(repeating: .unauthorized(status: 403), count: 4)
        #expect(isOrdinary)
    }

    @Test("A 403 whose body never ends is still a refusal, at the deadline (#145)", .timeLimit(.minutes(1)))
    func forbiddenTrickle() async {
        defer { StubURLProtocol.reset() }
        // Typed, or URLSession holds the headers back to guess a type from more
        // of the body, and there's no status to act on.
        StubURLProtocol.install { _ in
            StubExchange(status: 403, headers: ["Content-Type": "application/json"], chunks: [Data("{".utf8)], holdsOpen: true)
        }
        var client = makeClient()
        client.requestDeadline = .milliseconds(200)
        #expect(await refusals(client) == Array(repeating: .unauthorized(status: 403), count: 4))
    }

    @Test("A 401 never means the terms, even with their code (#145)")
    func termsCodeOnA401() async {
        defer { StubURLProtocol.reset() }
        StubURLProtocol.install { _ in .status(401, Self.termsRefusal) }
        #expect(await refusals(makeClient()) == Array(repeating: .unauthorized(status: 401), count: 4))
    }

    @Test("Server errors are retryable, client errors aren't, apart from 408 and 429")
    func retryability() {
        #expect(NtfyError.httpFailure(status: 500).isRetryable)
        #expect(NtfyError.httpFailure(status: 503).isRetryable)
        #expect(NtfyError.httpFailure(status: 429).isRetryable)
        #expect(NtfyError.httpFailure(status: 408).isRetryable)
        #expect(!NtfyError.httpFailure(status: 400).isRetryable)
        #expect(!NtfyError.httpFailure(status: 404).isRetryable)
    }

    // THREAT-MODEL I2
    @Test("A bad topic is refused before any request goes out")
    func invalidTopicNeverRequests() async {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }

        await #expect(throws: NtfyError.invalidTopic("a/b")) {
            try await makeClient().poll(topics: ["a/b"])
        }
        #expect(StubURLProtocol.requests.isEmpty)
    }

    // MARK: Config

    @Test("/v1/config is read from the server root")
    func config() async throws {
        StubURLProtocol.install { _ in .ok(Fixture.data("ntfy-config")) }
        defer { StubURLProtocol.reset() }

        let config = try await makeClient().config()
        #expect(config?.baseURL == "https://ntfy.Example.com")
        #expect(StubURLProtocol.requests.first?.path == "/v1/config")
    }

    @Test("A server without /v1/config, or with a page there, has no config")
    func configMissing() async throws {
        StubURLProtocol.install { _ in .status(404) }
        #expect(try await makeClient().config() == nil)

        StubURLProtocol.install { _ in .ok("<html>not ntfy</html>") }
        #expect(try await makeClient().config() == nil)
        StubURLProtocol.reset()
    }

    // MARK: Credential check (#6)

    @Test("Credentials are checked against /v1/account; a 401 is refused, a 404 passes")
    func verifyCredentials() async throws {
        StubURLProtocol.installSequence([.ok("{}"), .status(401), .status(404)])
        defer { StubURLProtocol.reset() }
        let client = makeClient(.token("tk_abc"))

        try await client.verifyCredentials()
        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.path == "/v1/account")
        #expect(request.authorization == "Bearer tk_abc")

        await #expect(throws: NtfyError.unauthorized(status: 401)) {
            try await client.verifyCredentials()
        }
        try await client.verifyCredentials()
    }

    // MARK: Account (#79)

    @Test("The account is read from /v1/account with the credentials; a 404 is nil")
    func account() async throws {
        let body = #"{"username":"eric","role":"user","subscriptions":[{"base_url":"https://ntfy.example.com","topic":"alerts","display_name":null}]}"#
        StubURLProtocol.installSequence([.ok(body), .status(404), .status(401)])
        defer { StubURLProtocol.reset() }
        let client = makeClient(.token("tk_abc"))

        let account = try #require(try await client.account())
        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.path == "/v1/account")
        #expect(request.authorization == "Bearer tk_abc")
        #expect(account.isSignedIn)
        #expect(account.entries == [NtfyAccount.Entry(baseURL: "https://ntfy.example.com", topic: "alerts")])

        #expect(try await client.account() == nil, "a server too old for the endpoint")
        await #expect(throws: NtfyError.unauthorized(status: 401)) {
            try await client.account()
        }
    }

    @Test("An account body that isn't an account, or is over the cap, is refused")
    func accountMalformed() async throws {
        let oversized = Data(repeating: 0x20, count: NtfyClient.singleBodyLimit + 1)
        StubURLProtocol.installSequence([.ok("<html>not ntfy</html>"), .ok(oversized)])
        defer { StubURLProtocol.reset() }
        let client = makeClient(.token("tk_abc"))

        await #expect(throws: NtfyError.malformedResponse("not an ntfy account")) {
            try await client.account()
        }
        await #expect(throws: NtfyError.self) {
            try await client.account()
        }
    }

    @Test("The account request isn't redirected off the server")
    func accountRedirect() async throws {
        StubURLProtocol.installSequence([
            .redirect(to: URL(string: "https://evil.example/v1/account")!),
            .ok(#"{"role":"user","subscriptions":[{"base_url":"https://evil.example","topic":"x"}]}"#),
        ])
        defer { StubURLProtocol.reset() }

        await #expect(throws: NtfyError.self) {
            try await makeClient(.token("tk_abc")).account()
        }
        #expect(StubURLProtocol.requests.count == 1, "the redirect isn't followed")
    }

    // MARK: Single stream

    @Test("A stream yields every line, control events included, then ends")
    func singleStream() async throws {
        StubURLProtocol.install { _ in
            .stream([
                Fixture.line("ntfy-event-open"),
                Fixture.line("ntfy-event-keepalive"),
                Fixture.line("ntfy-message-minimal"),
            ])
        }
        defer { StubURLProtocol.reset() }

        var events: [NtfyEvent] = []
        do {
            for try await message in makeClient().stream(topics: ["alerts"]) {
                events.append(message.event)
            }
            Issue.record("a clean close should finish with streamEnded")
        } catch NtfyError.streamEnded {
            // Expected.
        }
        #expect(events == [.open, .keepalive, .message])

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.path == "/alerts/json")
        #expect(request.queryValue("poll") == nil)
        #expect(request.queryValue("since") == nil, "a live stream asks for nothing old by default")
    }

    @Test("A line split across reads is reassembled")
    func splitLine() async throws {
        let line = Fixture.line("ntfy-message-full")
        let middle = line.count / 2
        StubURLProtocol.install { _ in .stream([line.prefix(middle), line.suffix(from: middle)]) }
        defer { StubURLProtocol.reset() }

        var titles: [String?] = []
        do {
            for try await message in makeClient().stream(topics: ["backups"]) {
                titles.append(message.title)
            }
        } catch NtfyError.streamEnded {}
        #expect(titles == ["Nightly backup"])
    }

    // MARK: Security audit, #48

    /// One poll line padded to about `size` bytes, newline included.
    nonisolated private static func pollLine(_ index: Int, size: Int = 1_024) -> Data {
        let head = #"{"id":"m\#(String(format: "%07d", index))","time":1700000000,"event":"message","topic":"alerts","message":""#
        let tail = "\"}\n"
        return Data((head + String(repeating: "x", count: max(0, size - head.utf8.count - tail.utf8.count)) + tail).utf8)
    }

    /// A body split into chunks, as a network would deliver it.
    nonisolated private static func chunked(_ body: Data, size: Int = 256 * 1024) -> StubExchange {
        StubExchange(chunks: stride(from: 0, to: body.count, by: size).map { body.subdata(in: $0..<min($0 + size, body.count)) })
    }

    // THREAT-MODEL G4
    @Test("F-fece639150: a poll past its cap keeps the complete lines, oldest first, and drops the cut one")
    func f_fece639150_pollTruncates() async throws {
        let lineSize = 1_024
        let total = NtfyClient.pollBodyLimit / lineSize + 500
        var body = Data(capacity: total * lineSize)
        for index in 0..<total { body.append(Self.pollLine(index, size: lineSize)) }
        let exchange = Self.chunked(body)
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }

        let poll = try await makeClient().poll(topics: ["alerts"])
        let messages = poll.messages
        #expect(poll.isTruncated, "sync has to know there's more (#100, F-92e9f27c9e)")

        // Exactly the lines that fit whole: the limit falls on a line
        // boundary here, so the cut line is the one that starts at it.
        let fitting = NtfyClient.pollBodyLimit / lineSize
        #expect(messages.count == fitting)
        #expect(messages.first?.id == "m0000000")
        #expect(messages.last?.id == "m\(String(format: "%07d", fitting - 1))")
    }

    @Test("F-fece639150: a poll that is one endless line yields nothing, not a crash or an error")
    func f_fece639150_pollEndlessLine() async throws {
        let body = Data(repeating: UInt8(ascii: "x"), count: NtfyClient.pollBodyLimit + 1_000)
        let exchange = Self.chunked(body)
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        #expect(try await makeClient().poll(topics: ["alerts"]).messages.isEmpty)
    }

    // THREAT-MODEL G4
    @Test("F-fece639150: a single-message response past its limit (256 KB since #105) is refused, the extension's path")
    func f_fece639150_messageTooLarge() async throws {
        var body = Fixture.data("ntfy-message-full")
        body.append(contentsOf: [0x0A])
        body.append(Data(repeating: 0x20, count: NtfyClient.messageBodyLimit))
        let exchange = Self.chunked(body)
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }

        await #expect(throws: NtfyError.malformedResponse("the response exceeded \(NtfyClient.messageBodyLimit) bytes")) {
            try await makeClient().message(id: "sPs71M8A2T", topic: "backups")
        }
    }

    @Test("F-fece639150: a declared Content-Length past the cap is refused before the body is read")
    func f_fece639150_declaredLength() async throws {
        StubURLProtocol.install { _ in
            StubExchange(headers: ["Content-Length": "\(500 << 20)"], chunks: [Fixture.data("ntfy-message-full")])
        }
        defer { StubURLProtocol.reset() }
        await #expect(throws: NtfyError.self) {
            try await makeClient().message(id: "sPs71M8A2T", topic: "backups")
        }
    }

    @Test("F-fece639150: a config response past 1 MB is refused")
    func f_fece639150_configTooLarge() async throws {
        let exchange = Self.chunked(Data(repeating: 0x20, count: NtfyClient.singleBodyLimit + 1))
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        await #expect(throws: NtfyError.self) { try await makeClient().config() }
    }

    @Test("F-fece639150: the status is checked before the body, so a huge 404 page is still a 404")
    func f_fece639150_statusFirst() async throws {
        var notFound = Self.chunked(Data(repeating: 0x20, count: NtfyClient.singleBodyLimit + 1))
        notFound.status = 404
        let exchange = notFound
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        #expect(try await makeClient().config() == nil, "a 404 means no config endpoint")
    }

    @Test("X-539e099878: clear, delete and the account check succeed on a huge body they never read")
    func x_539e099878_discardedBodies() async throws {
        let exchange = Self.chunked(Data(repeating: 0x20, count: 4 << 20))
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        let client = makeClient()
        try await client.clear(topic: "alerts", sequenceID: "seq1")
        try await client.delete(topic: "alerts", sequenceID: "seq1")
        try await client.verifyCredentials()
    }

    @Test("X-539e099878: a publish response past 1 MB is refused")
    func x_539e099878_publishTooLarge() async throws {
        let exchange = Self.chunked(Data(repeating: 0x20, count: NtfyClient.singleBodyLimit + 1))
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        await #expect(throws: NtfyError.self) {
            try await makeClient().publish(topic: "check", message: "hi")
        }
    }

    // THREAT-MODEL G4
    @Test("The bounded read stops at its limit: truncated, or an error")
    func boundedRead() async throws {
        let exchange = Self.chunked(Data(repeating: 0x41, count: 10_000), size: 1_000)
        StubURLProtocol.install { _ in exchange }
        defer { StubURLProtocol.reset() }
        let session = StubURLProtocol.makeSession()
        let request = URLRequest(url: URL(string: "https://ntfy.example.com/x")!)

        let cut = try await session.boundedData(for: request, limit: 4_096, overflow: .truncate, deadline: .seconds(30))
        #expect(cut.data.count == 4_096)
        #expect(cut.isTruncated)

        let whole = try await session.boundedData(for: request, limit: 10_000, overflow: .fail, deadline: .seconds(30))
        #expect(whole.data.count == 10_000, "a body exactly at the limit is fine")
        #expect(!whole.isTruncated)

        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            try await session.boundedData(for: request, limit: 9_999, overflow: .fail, deadline: .seconds(30))
        }
    }

    // THREAT-MODEL G4
    @Test("F-c4924de193: a bounded read hands back a redirect its rule refuses, and follows one it allows")
    func f_c4924de193_boundedReadRedirects() async throws {
        defer { StubURLProtocol.reset() }
        let session = StubURLProtocol.makeSession()
        let confirmed = URL(string: "https://hooks.example/run")!
        var request = URLRequest(url: confirmed)
        request.httpMethod = "POST"
        request.httpBody = Data("open=1".utf8)
        let rule: @Sendable (URLRequest) -> Bool = { MessageDetailView.followsActionRedirect($0, confirmed: confirmed) }

        StubURLProtocol.installSequence([.redirect(to: URL(string: "http://192.168.1.1/apply.cgi")!, status: 307), .ok("ran")])
        let refused = try await session.boundedData(for: request, limit: 1_024, overflow: .truncate, deadline: .seconds(30), followsRedirect: rule)
        #expect((refused.response as? HTTPURLResponse)?.statusCode == 307)
        #expect(StubURLProtocol.requests.map(\.url.host) == ["hooks.example"])

        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://hooks.example/run/2")!, status: 307), .ok("ran")])
        let followed = try await session.boundedData(for: request, limit: 1_024, overflow: .truncate, deadline: .seconds(30), followsRedirect: rule)
        #expect((followed.response as? HTTPURLResponse)?.statusCode == 200)
        #expect(followed.data == Data("ran".utf8))
        #expect(StubURLProtocol.requests.map(\.url.path) == ["/run", "/run/2"])
    }

    @Test("The bounded read works on the shared session the app uses, not only the stub's")
    func boundedReadSharedSession() async throws {
        // A data: URL loads locally, so nothing reaches the network.
        let body = Data(String(repeating: "a\n", count: 50_000).utf8)
        let request = URLRequest(url: URL(string: "data:text/plain;base64," + body.base64EncodedString())!)

        let whole = try await URLSession.shared.boundedData(for: request, limit: 200_000, overflow: .fail, deadline: .seconds(30))
        #expect(whole.data == body)
        let cut = try await URLSession.shared.boundedData(for: request, limit: 4_096, overflow: .truncate, deadline: .seconds(30))
        #expect(cut.data == body.prefix(4_096))
        #expect(cut.isTruncated)
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            try await URLSession.shared.boundedData(for: request, limit: 4_096, overflow: .fail, deadline: .seconds(30))
        }
    }

    @Test("A cut poll drops its unfinished last line, and a whole one keeps it")
    func completeLines() async throws {
        let first = #"{"id":"a","time":1700000000,"event":"message","topic":"alerts"}"#
        let second = #"{"id":"b","time":1700000000,"event":"message","topic":"alerts"}"#
        let body = Data("\(first)\n\(second)".utf8)
        #expect(try await NtfyClient.decodePoll(body, isTruncated: true).messages.map(\.id) == ["a"])
        #expect(try await NtfyClient.decodePoll(body, isTruncated: false).messages.map(\.id) == ["a", "b"])
        #expect(try await NtfyClient.decodePoll(Data(second.utf8), isTruncated: true).messages.isEmpty)
    }
}
