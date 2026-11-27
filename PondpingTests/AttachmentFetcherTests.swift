//
//  AttachmentFetcherTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// `AttachmentFetcher` over the stub `URLProtocol` (#10). Serialized, because
/// the stub's state is static.
@Suite("Attachment fetcher", .serialized)
struct AttachmentFetcherTests {

    let fetcher = AttachmentFetcher(session: StubURLProtocol.makeSession())
    let url = URL(string: "https://ntfy.example.com/file/abc.png")!

    init() { StubURLProtocol.reset() }

    @Test("The body lands in a temporary file, with the credentials and the network rule on the request")
    func downloads() async throws {
        let body = Data((0..<600_000).map { UInt8($0 % 251) })
        StubURLProtocol.install { _ in .ok(body) }

        let file = try await fetcher.fetch(url, credentials: .token("tk_abc"), allowsExpensiveNetwork: false, maxBytes: nil)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(try Data(contentsOf: file) == body)
        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.authorization == "Bearer tk_abc")
        #expect(request.headers["User-Agent"]?.hasPrefix("Pondping/") == true)
        #expect(!request.allowsExpensiveNetworkAccess)
        #expect(!request.allowsConstrainedNetworkAccess)
    }

    @Test("No credentials, no Authorization header; Always allows any network")
    func anonymous() async throws {
        StubURLProtocol.install { _ in .ok("x") }
        let file = try await fetcher.fetch(url, credentials: nil, allowsExpensiveNetwork: true, maxBytes: nil)
        try? FileManager.default.removeItem(at: file)

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.authorization == nil)
        #expect(request.allowsExpensiveNetworkAccess)
    }

    @Test("A declared length over the cap is refused before reading")
    func declaredTooLarge() async {
        StubURLProtocol.install { _ in StubExchange(headers: ["Content-Length": "2000"], chunks: [Data(count: 2_000)]) }
        await #expect(throws: AttachmentFetchError.overSizeLimit) {
            try await fetcher.fetch(url, credentials: nil, allowsExpensiveNetwork: true, maxBytes: 1_000)
        }
    }

    @Test("A body over the cap is refused while reading, whatever the headers said")
    func streamedTooLarge() async {
        // No Content-Length, delivered in pieces, as a chunked response is.
        let chunk = Data(count: 200_000)
        StubURLProtocol.install { _ in StubExchange(chunks: Array(repeating: chunk, count: 4)) }
        await #expect(throws: AttachmentFetchError.overSizeLimit) {
            try await fetcher.fetch(url, credentials: nil, allowsExpensiveNetwork: true, maxBytes: 500_000)
        }
    }

    @Test("A body exactly at the cap is fine")
    func atTheCap() async throws {
        StubURLProtocol.install { _ in .ok(Data(count: 1_000)) }
        let file = try await fetcher.fetch(url, credentials: nil, allowsExpensiveNetwork: true, maxBytes: 1_000)
        #expect(try Data(contentsOf: file).count == 1_000)
        try? FileManager.default.removeItem(at: file)
    }

    @Test("404 and 410 mean the server's copy is gone; other failures carry their status", arguments: [
        (404, AttachmentFetchError.gone),
        (410, .gone),
        (500, .httpFailure(status: 500)),
        (401, .httpFailure(status: 401)),
        (302, .redirectRefused),
    ])
    func failures(status: Int, expected: AttachmentFetchError) async {
        StubURLProtocol.install { _ in .status(status) }
        await #expect(throws: expected) {
            try await fetcher.fetch(url, credentials: nil, allowsExpensiveNetwork: true, maxBytes: nil)
        }
    }
}
