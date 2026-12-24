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

    let fetcher: AttachmentFetcher
    let url = URL(string: "https://ntfy.example.com/file/abc.png")!

    /// The session is made after `reset()`, not in the property's initializer,
    /// which runs first and would stamp it with the retired generation (#60).
    init() {
        StubURLProtocol.reset()
        fetcher = AttachmentFetcher(session: StubURLProtocol.makeSession())
    }

    @Test("The body lands in a temporary file, with the credentials and the network rule on the request")
    func downloads() async throws {
        let body = Data((0..<600_000).map { UInt8($0 % 251) })
        StubURLProtocol.install { _ in .ok(body) }

        let file = try await fetcher.fetch(url, credentials: .token("tk_abc"), followsRedirectsOffOrigin: false, allowsExpensiveNetwork: false, maxBytes: nil)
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
        let file = try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
        try? FileManager.default.removeItem(at: file)

        let request = try #require(StubURLProtocol.requests.first)
        #expect(request.authorization == nil)
        #expect(request.allowsExpensiveNetworkAccess)
    }

    // THREAT-MODEL I16
    @Test("A declared length over the cap is refused before reading")
    func declaredTooLarge() async {
        StubURLProtocol.install { _ in StubExchange(headers: ["Content-Length": "2000"], chunks: [Data(count: 2_000)]) }
        await #expect(throws: AttachmentFetchError.overSizeLimit) {
            try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: 1_000)
        }
    }

    // THREAT-MODEL I16
    @Test("A body over the cap is refused while reading, whatever the headers said")
    func streamedTooLarge() async {
        // No Content-Length, delivered in pieces, as a chunked response is.
        let chunk = Data(count: 200_000)
        StubURLProtocol.install { _ in StubExchange(chunks: Array(repeating: chunk, count: 4)) }
        await #expect(throws: AttachmentFetchError.overSizeLimit) {
            try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: 500_000)
        }
    }

    @Test("A body exactly at the cap is fine")
    func atTheCap() async throws {
        StubURLProtocol.install { _ in .ok(Data(count: 1_000)) }
        let file = try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: 1_000)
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
            try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
        }
    }

    // MARK: Redirects (#50)

    // THREAT-MODEL I15
    @Test("F-a5c5535d99: an automatic download without credentials refuses a redirect to another host")
    func f_a5c5535d99_automaticRefusesOtherHost() async {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://tracker.example/pixel")!), .ok("elsewhere")])
        await #expect(throws: AttachmentFetchError.redirectRefused) {
            try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
        }
        #expect(StubURLProtocol.requests.map(\.url.host) == ["ntfy.example.com"])
    }

    // THREAT-MODEL I15
    @Test(
        "F-a5c5535d99: another scheme or port is another origin too",
        arguments: ["http://ntfy.example.com/file/b.png", "https://ntfy.example.com:8443/file/b.png", "http://192.168.1.1/admin"]
    )
    func f_a5c5535d99_otherSchemeOrPort(target: String) async {
        StubURLProtocol.installSequence([.redirect(to: URL(string: target)!), .ok("elsewhere")])
        await #expect(throws: AttachmentFetchError.redirectRefused) {
            try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
        }
        #expect(StubURLProtocol.requests.count == 1)
    }

    // THREAT-MODEL I15
    @Test("X-bf05050bb9: with credentials, a redirect to or from a port that can't be read is refused (#121)")
    func x_bf05050bb9_unreadablePort() async throws {
        let odd = try #require(URL(string: "https://ntfy.example.com:99999999999999999999/file/b.png"))
        for (from, to) in [(url, odd), (odd, url)] {
            StubURLProtocol.installSequence([.redirect(to: to), .ok("elsewhere")])
            await #expect(throws: AttachmentFetchError.redirectRefused) {
                try await fetcher.fetch(from, credentials: .token("tk_abc"), followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
            }
            #expect(StubURLProtocol.requests.count == 1)
        }
    }

    @Test("F-a5c5535d99: a redirect on the file's own origin is still followed")
    func f_a5c5535d99_sameOriginFollowed() async throws {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://NTFY.example.com:443/file/moved.png")!), .ok("moved")])
        let file = try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true, maxBytes: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Data("moved".utf8))
        #expect(StubURLProtocol.requests.map(\.url.path) == ["/file/abc.png", "/file/moved.png"])
    }

    @Test("A tap with no credentials follows a redirect anywhere, as a browser would")
    func tapFollowsOtherHost() async throws {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://cdn.example/report.pdf")!), .ok("report")])
        let file = try await fetcher.fetch(url, credentials: nil, followsRedirectsOffOrigin: true, allowsExpensiveNetwork: true, maxBytes: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Data("report".utf8))
        #expect(StubURLProtocol.requests.map(\.url.host) == ["ntfy.example.com", "cdn.example"])
    }

    // THREAT-MODEL I15
    @Test("Credentials win over the flag: a redirect off the server is refused even on a tap")
    func credentialsRefuseOtherHost() async {
        StubURLProtocol.installSequence([.redirect(to: URL(string: "https://cdn.example/a.png")!), .ok("x")])
        await #expect(throws: AttachmentFetchError.redirectRefused) {
            try await fetcher.fetch(url, credentials: .token("tk_abc"), followsRedirectsOffOrigin: true, allowsExpensiveNetwork: true, maxBytes: nil)
        }
        #expect(StubURLProtocol.requests.count == 1)
    }

    // THREAT-MODEL I15
    @Test("F-09f65ca46c: the attachment session keeps no cookies or cache, so a host can't link one download to the next (#82)")
    func f_09f65ca46c_attachmentSessionKeepsNoCookies() {
        let configuration = AttachmentFetcher.sharedSession.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil)
    }

    // THREAT-MODEL I15
    @Test("X-62311c82eb: the attachment session keeps no credentials, so a host can't link one download to the next (#97)")
    func x_62311c82eb_attachmentSessionKeepsNoCredentials() {
        #expect(AttachmentFetcher.sharedSession.configuration.urlCredentialStorage == nil)
    }
}
