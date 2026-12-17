//
//  StubURLProtocolTests.swift
//  PondpingTests
//

import Foundation
import Testing

/// The stub's guard against requests that outlive their test (#60).
/// Serialized, because the stub's state is static.
@Suite("URL stub", .serialized)
struct StubURLProtocolTests {

    private let url = URL(string: "https://ntfy.example.com/alerts/json")!

    init() { StubURLProtocol.reset() }

    @Test("A session made before reset() is answered with a 502, never recorded or handed to the handler")
    func olderSessionIgnored() async throws {
        defer { StubURLProtocol.reset() }
        let earlier = StubURLProtocol.makeSession()
        StubURLProtocol.reset()

        let calls = LockedCounter()
        StubURLProtocol.install { _ in
            _ = calls.next()
            return .ok("served")
        }

        let (_, stale) = try await earlier.data(from: url)
        #expect((stale as? HTTPURLResponse)?.statusCode == 502)
        #expect(StubURLProtocol.requests.isEmpty)
        #expect(calls.count == 0)

        let (data, fresh) = try await StubURLProtocol.makeSession().data(from: url)
        #expect((fresh as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == Data("served".utf8))
        #expect(StubURLProtocol.requests.count == 1)
        #expect(calls.count == 1)
    }

    @Test("A session made before install() is served, and the generation stamp stays out of the recorded headers")
    func sessionBeforeInstallServed() async throws {
        defer { StubURLProtocol.reset() }
        let session = StubURLProtocol.makeSession()
        StubURLProtocol.install { _ in .ok("served") }

        var request = URLRequest(url: url)
        request.setValue("Bearer tk_abc", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)

        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let recorded = try #require(StubURLProtocol.requests.first)
        #expect(recorded.authorization == "Bearer tk_abc")
        #expect(recorded.headers[StubURLProtocol.generationHeader] == nil)
    }
}
