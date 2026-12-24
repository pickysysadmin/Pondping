//
//  ConnectionCloseTests.swift
//  PondpingTests
//

import Foundation
import Network
import os
import Testing
@testable import Pondping

#if os(macOS)
private nonisolated let canListenForConnections = false
#else
private nonisolated let canListenForConnections = true
#endif

/// Giving up on a response that hasn't ended closes its connection (#127).
///
/// The fifth security audit claimed it doesn't (F-e71adccde5, X-7040136d72).
/// It does, but Apple doesn't document that, so this asks a real server on the
/// loopback interface whether it still does (`docs/notes/83-audit-5-small-fixes.md`).
///
/// Not on the Mac: the app's sandbox, which the tests run in, refuses to let it
/// listen, and an entitlement for a test isn't worth shipping.
@Suite("Connections close", .serialized, .enabled(if: canListenForConnections))
struct ConnectionCloseTests {

    /// Answers one request with `body` in one chunk and never ends the
    /// response. Says when the client has closed the connection.
    private final class Server: Sendable {
        let listener: NWListener
        private let closed = OSAllocatedUnfairLock(initialState: false)
        var isClosed: Bool { closed.withLock { $0 } }

        init(body: Data) throws {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [closed] connection in
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
                response += Data("\(String(body.count, radix: 16))\r\n".utf8) + body + Data("\r\n".utf8)
                let answer = response
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { _, _, _, _ in
                    connection.send(content: answer, completion: .contentProcessed { _ in })
                    // Nothing more is coming from the client, so this ends
                    // only when it closes.
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { _, _, isComplete, error in
                        if isComplete || error != nil { closed.withLock { $0 = true } }
                        connection.cancel()
                    }
                }
            }
        }

        func start() async throws -> URL {
            await withCheckedContinuation { continuation in
                let isResumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { state in
                    // A refusal too, so the port check below fails at once
                    // rather than at the time limit.
                    switch state {
                    case .ready, .failed, .waiting: break
                    default: return
                    }
                    let isFirst = isResumed.withLock { done in
                        defer { done = true }
                        return !done
                    }
                    if isFirst { continuation.resume() }
                }
                listener.start(queue: .global())
            }
            let port = try #require(listener.port)
            return try #require(URL(string: "http://127.0.0.1:\(port.rawValue)"))
        }

        func waitForClose() async throws -> Bool {
            for _ in 0..<500 where !isClosed {
                try await Task.sleep(for: .milliseconds(10))
            }
            return isClosed
        }
    }

    @Test("F-e71adccde5: a stream the reader of it leaves early closes its connection (#127)", .timeLimit(.minutes(1)))
    func f_e71adccde5_stream() async throws {
        let line = #"{"id":"abcdefghijkl","time":1700000000,"event":"message","topic":"alerts","message":"body"}"# + "\n"
        let server = try Server(body: Data(line.utf8))
        defer { server.listener.cancel() }
        let address = try NtfyServerURL(try await server.start().absoluteString)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        for try await message in NtfyClient(server: address, session: session).stream(topics: ["alerts"]) {
            #expect(message.id == "abcdefghijkl")
            break
        }

        #expect(try await server.waitForClose())
    }

    @Test("X-7040136d72: a download given up over its size limit closes its connection (#127)", .timeLimit(.minutes(1)))
    func x_7040136d72_download() async throws {
        let server = try Server(body: Data(count: 600_000))
        defer { server.listener.cancel() }
        let url = try await server.start().appending(path: "file/big.bin")
        let destination = FileManager.default.temporaryDirectory.appending(path: "ConnectionClose-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        await #expect(throws: AttachmentFetchError.overSizeLimit) {
            try await AttachmentFetcher(session: session).fetch(
                url, credentials: nil, followsRedirectsOffOrigin: false, allowsExpensiveNetwork: true,
                maxBytes: 1_000, to: destination
            )
        }

        #expect(try await server.waitForClose())
    }
}
