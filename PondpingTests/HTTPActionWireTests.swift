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
        // #129: what would make a server do something else than the method
        // the reader confirmed.
        ["X-HTTP-Method-Override": "DELETE"],
        ["x-http-method": "DELETE"],
        ["X-METHOD-OVERRIDE": "DELETE"],
        ["X_HTTP_Method_Override": "DELETE"],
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
    /// What every request is answered with.
    private var response = LoopbackRecorder.ok

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackRecorder")
    /// Touched only on `queue`.
    private var received: [ObjectIdentifier: Data] = [:]
    private var order: [ObjectIdentifier] = []
    private var closed = 0

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    private init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    static func start(response: String? = nil) async throws -> LoopbackRecorder {
        let server = try LoopbackRecorder()
        if let response { server.response = response }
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
    private func read(_ connection: NWConnection, answered: Bool = false) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, error in
            guard let self else { return }
            let id = ObjectIdentifier(connection)
            if received[id] == nil { order.append(id) }
            received[id, default: Data()].append(data ?? Data())
            var answered = answered
            if !answered, received[id]?.range(of: Data("\r\n\r\n".utf8)) != nil {
                answered = true
                connection.send(content: Data(response.utf8), completion: .idempotent)
            }
            if done || error != nil {
                closed += 1
                connection.cancel()
            } else {
                read(connection, answered: answered)
            }
        }
    }

    /// What each connection sent, once `count` of them have closed.
    func requests(atLeast count: Int) async throws -> [String] {
        for _ in 0..<500 {
            let done: [String]? = queue.sync {
                closed >= count && closed == order.count
                    ? order.map { String(decoding: received[$0] ?? Data(), as: UTF8.self) } : nil
            }
            if let done { return done }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("no connection closed within 10 s")
        return []
    }
}
#endif
