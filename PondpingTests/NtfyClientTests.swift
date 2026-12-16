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

    @Test("A poll returns every decodable message in order and skips the rest")
    func pollSkipsBadLines() async throws {
        StubURLProtocol.install { _ in .ok(Fixture.data("ntfy-poll", extension: "ndjson")) }
        defer { StubURLProtocol.reset() }

        let messages = try await makeClient().poll(topics: ["alerts"])
        #expect(messages.map(\.id) == ["m0000000001", "m0000000002", "m0000000003"])
    }

    @Test("An empty poll is an empty list, not an error")
    func emptyPoll() async throws {
        StubURLProtocol.install { _ in .ok("") }
        defer { StubURLProtocol.reset() }
        #expect(try await makeClient().poll(topics: ["alerts"]).isEmpty)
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

    @Test("Server errors are retryable, client errors aren't, apart from 408 and 429")
    func retryability() {
        #expect(NtfyError.httpFailure(status: 500).isRetryable)
        #expect(NtfyError.httpFailure(status: 503).isRetryable)
        #expect(NtfyError.httpFailure(status: 429).isRetryable)
        #expect(NtfyError.httpFailure(status: 408).isRetryable)
        #expect(!NtfyError.httpFailure(status: 400).isRetryable)
        #expect(!NtfyError.httpFailure(status: 404).isRetryable)
    }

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
}
