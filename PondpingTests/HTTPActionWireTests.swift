//
//  HTTPActionWireTests.swift
//  PondpingTests
//

import Foundation
import Network
import Testing
@testable import Pondping

/// What an `http` action really puts on the wire (#122), read by a listener on
/// loopback. The URL stub sees a `URLRequest`, not the bytes CFNetwork writes,
/// and the fault was in the bytes.
///
/// iOS only: on the Mac the tests run inside the sandboxed app, which may not
/// listen ("Operation not permitted"), and the app gets no server entitlement
/// for a test's sake. What CFNetwork writes was checked on macOS 27.3 by
/// hand (`docs/notes/56-http-action-confirmation.md`).
#if os(iOS)
@Suite(.timeLimit(.minutes(1)))
struct HTTPActionWireTests {

    private static let hostile: [[String: String]] = [
        ["X: y\r\nHost: other.example\r\nX-Z": "1"],
        ["X: y\r\n\r\nGET /two HTTP/1.1\r\nHost": "other.example"],
        ["X: y\nHost: other.example\nX": "1"],
        ["Host: other.example, X": "1"],
        [" Host": "other.example"],
        ["Host ": "other.example"],
        ["Ｈost": "other.example"],
        ["X-A": "1\r\n other.example"],
        ["X-A": "1\u{0}other.example"],
        // #130: what the UTF-8 encoding must not get past the check, and
        // what HTTP/2 would leave out.
        ["X-A": "✅\r\n other.example"],
        ["X-A": "é\n\u{301}Host: other.example"],
        ["X-A": "✅\u{0}other.example"],
        ["X-A": "1\u{B}other.example"],
        ["X-A": "1\u{7F}other.example"],
        // #129: what would make a server do something else than the method
        // the reader confirmed.
        ["X-HTTP-Method-Override": "DELETE"],
        ["x-http-method": "DELETE"],
        ["X-METHOD-OVERRIDE": "DELETE"],
        ["X_HTTP_Method_Override": "DELETE"],
        // #133: what HTTP/2 would leave out. This listener speaks HTTP/1.1,
        // where they would arrive.
        ["Keep-Alive": "timeout=5"],
        ["proxy-connection": "keep-alive"],
    ]

    // THREAT-MODEL I19
    @Test("X-6836ee2aec: a hostile header reaches no server, and a clean action arrives as confirmed (#122)")
    func x_6836ee2aec_onTheWire() async throws {
        let server = try await LoopbackRecorder.start()
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/garage/%2e%2e/a%20b?open=1#frag"

        for headers in Self.hostile {
            let action = NtfyAction(kind: .http, label: "Go", url: url, headers: headers)
            if let request = HTTPActionRequest(action) {
                _ = await MessageDetailView.sendHTTPAction(request)
            }
        }
        // Then one that's fine, which must be the only one that arrived.
        let action = NtfyAction(kind: .http, label: "Go", url: url, method: "put", headers: ["X-Token": "abc"])
        let request = try #require(HTTPActionRequest(action))
        #expect(await MessageDetailView.sendHTTPAction(request) == "Go: done.")

        let received = try await server.requests(atLeast: 1)
        #expect(received.count == 1, "\(received)")
        let sent = try #require(received.last)
        // The request line is the confirmation's method and path.
        #expect(sent.hasPrefix("PUT \(request.target) HTTP/1.1\r\n"), "\(sent)")
        #expect(request.target == "/garage/%2e%2e/a%20b?open=1")
        #expect(sent.components(separatedBy: "\r\nHost: ").count == 2, "\(sent)")
        #expect(sent.contains("\r\nHost: 127.0.0.1:\(server.port)\r\n"), "\(sent)")
        #expect(sent.contains("\r\nX-Token: abc\r\n"), "\(sent)")
        #expect(!sent.contains("other.example"), "\(sent)")
        #expect(!received.joined().contains("DELETE"), "\(received)")
    }

    /// Values whose UTF-8 CFNetwork might cut, trim or read as something
    /// else (#130): beyond Latin-1, bytes 0x80 to 0x9F (U+0085 is C2 85, and
    /// 85 ends a line in Latin-1), a last byte of A0, code points ending in 0A
    /// and 0D, line separators, fullwidth forms, long values, and text that
    /// already looks mis-decoded.
    private static let values: [String] = [
        "✅ done", "Café", "voilà", "Å", "a\u{85}b\u{85}", "a\u{A0}",
        String(String.UnicodeScalarView((0x80...0x9F).compactMap { Unicode.Scalar($0) })),
        "a\u{2028}b\u{2029}", "a \u{301}", "\u{10A}", "a\u{10D}b", "\u{10D}\u{10A}Host: other.example",
        "Ｈｏｓｔ：　ｘ　", "CafÃ© â\u{9C}\u{85}", "\u{FEFF}a\u{FEFF}", "a   b\t\tc", "",
        String(repeating: "é✅", count: 8_000), String(repeating: "a", count: 60_000),
        "Bearer abc.DEF_123~+/= ;,\"'()",
    ]

    // THREAT-MODEL I19
    @Test("A header value arrives as the publisher's UTF-8, never cut short or changed (#130)")
    func headerValuesArriveAsUTF8() async throws {
        let server = try await LoopbackRecorder.start()
        defer { server.stop() }
        let url = "http://127.0.0.1:\(server.port)/"
        // The names CFNetwork knows, which it might treat differently, and
        // blanks at the ends, which aren't part of a value and are left off.
        var cases = Self.values.map { (name: "X-V", value: $0, expected: $0) }
        for name in ["Authorization", "Cookie", "Content-Type", "User-Agent", "Title"] {
            cases.append((name, "Bearer é✅", "Bearer é✅"))
            cases.append((name, " \t é✅ \t", "é✅"))
        }
        cases.append(("X-V", "  padded\t", "padded"))
        cases.append(("X-V", " \t ", ""))

        for (index, one) in cases.enumerated() {
            let headers = [one.name: one.value]
            let request = try #require(HTTPActionRequest(NtfyAction(kind: .http, label: "Go", url: url, headers: headers)))
            // Only what's sent is encoded.
            #expect(request.headers == headers)
            #expect(await MessageDetailView.sendHTTPAction(request) == "Go: done.")
            let received = try await server.rawRequests(atLeast: index + 1)
            try #require(received.count == index + 1)
            let line = Data("\r\n\(one.name): \(one.expected)\r\n".utf8)
            #expect(received[index].range(of: line) != nil,
                    "\(one.name), case \(index): \(received[index].prefix(600).map { String(format: "%02x", $0) }.joined())")
        }
    }

    /// A redirect on the confirmed origin is followed with the request the
    /// system builds from the first, so the values must survive that too
    /// (#130).
    @Test("A header value is the same UTF-8 after a redirect (#130)")
    func headerValuesAfterARedirect() async throws {
        let server = try await LoopbackRecorder.start(
            response: "HTTP/1.1 307 Temporary Redirect\r\nLocation: /next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            redirecting: "/first")
        defer { server.stop() }
        let headers = ["Title": "✅ done", "Cookie": "c=é", "User-Agent": "ü/1", "Content-Type": "text/é"]
        let request = try #require(HTTPActionRequest(
            NtfyAction(kind: .http, label: "Go", url: "http://127.0.0.1:\(server.port)/first", headers: headers)))
        #expect(await MessageDetailView.sendHTTPAction(request) == "Go: done.")
        let received = try await server.rawRequests(atLeast: 2)
        try #require(received.count == 2)
        #expect(received[1].starts(with: Data("POST /next HTTP/1.1\r\n".utf8)))
        for (name, value) in headers {
            #expect(received[1].range(of: Data("\r\n\(name): \(value)\r\n".utf8)) != nil, "\(name)")
        }
    }

    /// The check is in the app because the system has none: seen on 27.3. If
    /// this fails, CFNetwork has started refusing such a name. It also shows
    /// that the listener would see one.
    @Test("X-6836ee2aec: CFNetwork writes a header name as given (#122)")
    func systemWritesNamesAsGiven() async throws {
        let server = try await LoopbackRecorder.start()
        defer { server.stop() }
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/")))
        request.setValue("1", forHTTPHeaderField: "X: y\r\nHost: other.example\r\nX-Z")

        _ = try await MessageDetailView.actionSession.data(for: request) // network-rule: a test's own listener

        let received = try await server.requests(atLeast: 1)
        #expect(received.first?.contains("\r\nHost: other.example\r\n") == true, "\(received)")
    }
}

/// An HTTP server that records what each connection sent, byte for byte, on a
/// loopback port the system picks.
nonisolated final class LoopbackRecorder: @unchecked Sendable {

    private static let ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    /// What every request is answered with, or with `redirecting` set, the
    /// request for that path alone. Any other then gets `ok`.
    private var response = LoopbackRecorder.ok
    private var redirecting: String?

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackRecorder")
    /// What each connection sent, in the order they arrived. Touched only on
    /// `queue`.
    ///
    /// **Numbered, not keyed by `ObjectIdentifier`.** A new `NWConnection`
    /// can be given a freed one's address, so two requests were recorded as
    /// one, with more connections closed than counted, and the wait below
    /// never ended (seen once in #129, and again in #130).
    private var received: [Data] = []
    private var closed = 0

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    private init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start(response: String? = nil, redirecting: String? = nil) async throws -> LoopbackRecorder {
        let server = try LoopbackRecorder()
        if let response { server.response = response }
        server.redirecting = redirecting
        let states = AsyncStream<NWListener.State> { continuation in
            server.listener.stateUpdateHandler = { continuation.yield($0) }
        }
        server.listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return }
            connection.start(queue: server.queue)
            server.read(connection)
        }
        server.listener.start(queue: server.queue)
        for await state in states {
            switch state {
            case .ready: return server
            case .failed(let error), .waiting(let error): throw error
            case .cancelled: throw CancellationError()
            default: continue
            }
        }
        throw CancellationError()
    }

    func stop() { listener.cancel() }

    /// Answers once the headers are in, then reads on until the client closes,
    /// so that anything sent after them is recorded too.
    private func read(_ connection: NWConnection, index: Int? = nil, answered: Bool = false) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, error in
            guard let self else { return }
            // Numbered when it first has something to say.
            let index = index ?? received.count
            if index == received.count { received.append(Data()) }
            received[index].append(data ?? Data())
            var answered = answered
            if !answered, received[index].range(of: Data("\r\n\r\n".utf8)) != nil {
                answered = true
                let line = String(decoding: received[index].prefix { $0 != 0x0D }, as: UTF8.self)
                let answersOK = redirecting.map { !line.contains(" \($0) ") } ?? false
                connection.send(content: Data((answersOK ? Self.ok : response).utf8), completion: .idempotent)
            }
            if done || error != nil {
                closed += 1
                connection.cancel()
            } else {
                read(connection, index: index, answered: answered)
            }
        }
    }

    /// What each connection sent, once `count` of them have closed.
    func requests(atLeast count: Int) async throws -> [String] {
        try await rawRequests(atLeast: count).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The same as bytes, for what a `String` would compare or decode away
    /// (#130).
    func rawRequests(atLeast count: Int) async throws -> [Data] {
        for _ in 0..<500 {
            let done: [Data]? = queue.sync {
                closed >= count && closed == received.count ? received : nil
            }
            if let done { return done }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Says how far it got, so that a timeout can be traced.
        let state = queue.sync {
            "\(closed) of \(received.count) closed, wanted \(count); the last sent \(received.last?.count ?? 0) bytes"
        }
        Issue.record("no connection closed within 10 s: \(state)")
        return []
    }
}
#endif
