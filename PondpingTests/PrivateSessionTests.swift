//
//  PrivateSessionTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Sessions that keep nothing between requests (#97).
@Suite("Private sessions")
struct PrivateSessionTests {

    private let server = try! NtfyServerURL("https://ntfy.example.com")

    private func expectKeepsNothing(_ session: URLSession) {
        let configuration = session.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
    }

    @Test("The factory clears every store, even from a configuration that has them on disk")
    func factory() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = 42
        let session = URLSession.keepingNothing(configuration)
        expectKeepsNothing(session)
        #expect(session.configuration.timeoutIntervalForResource == 42, "the caller's timeouts are kept")
        expectKeepsNothing(.keepingNothing())
    }

    // THREAT-MODEL I23
    @Test("F-3a7ab79f71: the app's ntfy client keeps no cookies and isn't on the shared session (#97)")
    func f_3a7ab79f71_ntfyClientKeepsNoCookies() throws {
        let client = try #require(NtfyClient.factory(server, .token("tk_secret")) as? NtfyClient)
        #expect(client.session !== URLSession.shared)
        expectKeepsNothing(client.session)
    }

    // THREAT-MODEL I23
    @Test("F-b96467eca3: a signed-in ntfy request has no cache to leave its credentials in (#97)")
    func f_b96467eca3_ntfyClientKeepsNoCache() {
        // As the push check builds it, without the factory.
        let client = NtfyClient(server: server, credentials: .token("tk_secret"))
        #expect(client.session.configuration.urlCache == nil)
        #expect(client.session.configuration.urlCredentialStorage == nil)
    }

    // THREAT-MODEL I23
    @Test("F-b96467eca3: what an earlier build left in the shared cache and cookie store is cleared (#97)")
    func f_b96467eca3_purgesLeftovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // One instance per launch: the earlier build's, this launch's, and one
        // to look at the disk. A `URLCache` can still answer from memory after
        // `removeAllCachedResponses`, and it reads and writes the disk late.
        func open() -> URLCache { URLCache(memoryCapacity: 1 << 20, diskCapacity: 10 << 20, directory: directory) }
        func isOnDisk(_ request: URLRequest) -> Bool { open().cachedResponse(for: request) != nil }
        func wait(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<100 {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return condition()
        }
        let url = try #require(URL(string: "https://ntfy.example.com/v1/account"))
        let request = URLRequest(url: url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let earlier = open()
        earlier.storeCachedResponse(CachedURLResponse(response: response, data: Data("tk_secret".utf8)), for: request)
        // A store of its own, so the test doesn't touch the shared one.
        let cookies = try #require(URLSessionConfiguration.ephemeral.httpCookieStorage)
        cookies.setCookie(try #require(HTTPCookie(properties: [
            .name: "track", .value: "device-1", .domain: "example.com", .path: "/",
        ])))
        try #require(try await wait { isOnDisk(request) })
        try #require(cookies.cookies?.count == 1)

        await SharedSessionLeftovers.purge(cache: open(), cookies: cookies)

        #expect(try await wait { !isOnDisk(request) })
        #expect(cookies.cookies?.isEmpty != false)
    }
}
