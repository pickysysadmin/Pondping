//
//  StubNtfyAPI.swift
//  PondpingTests
//

import Foundation
import os
@testable import Pondping

/// A scripted ntfy server for `SyncEngine` and `SubscriptionManager` tests
/// (#6). One instance stands behind every client the factory builds, so a
/// test sees every request whichever server it went to.
///
/// Polls answer from `pollHandler`. Each `events(topics:)` call opens a
/// stream the test drives with `send(_:)`, so a test decides exactly when a
/// stream connects, delivers or fails.
nonisolated final class StubNtfyAPI: @unchecked Sendable {

    struct Poll: Equatable {
        let server: String
        let topics: [String]
        let since: NtfySince
    }

    struct Stream {
        let server: String
        let topics: [String]
        let continuation: AsyncStream<NtfySubscription.Event>.Continuation
    }

    /// A read-sync clear (#28).
    struct Clear: Equatable {
        let server: String
        let topic: String
        let sequenceID: String
    }

    /// A server delete (#42). The same shape as a clear.
    typealias Delete = Clear

    private let lock = NSLock()
    private var _clears: [Clear] = []
    private var _deletes: [Delete] = []
    private var _polls: [Poll] = []
    private var _streams: [Stream] = []
    private var _credentialsSeen: [NtfyCredentials?] = []

    /// Answers a poll. Defaults to no messages.
    var pollHandler: @Sendable (Poll) throws -> [NtfyMessage] = { _ in [] }
    /// How many messages a poll hands over at a time (#114). All, by default.
    var pollBatchSize: Int?
    /// Throws to drop the connection after the last batch (#114).
    var pollFailure: @Sendable (Poll) throws -> Void = { _ in }
    /// Whether an answer was cut short (#100). Defaults to never.
    var truncates: @Sendable (Poll) -> Bool = { _ in false }
    /// Whether the server says it left out the oldest messages (#109).
    var dropsOldest: @Sendable (Poll) -> Bool = { _ in false }
    var configHandler: @Sendable (String) throws -> NtfyServerConfig? = { NtfyServerConfig(baseURL: $0) }
    var verifyHandler: @Sendable (NtfyCredentials?) throws -> Void = { _ in }
    /// Answers `/v1/account` (#79). Defaults to an anonymous account.
    var accountHandler: @Sendable (String, NtfyCredentials?) throws -> NtfyAccount? = { _, _ in
        NtfyAccount(username: "*", role: "anonymous")
    }
    /// Answers a clear. Defaults to success.
    var clearHandler: @Sendable (Clear) throws -> Void = { _ in }
    /// Answers a delete. Defaults to success.
    var deleteHandler: @Sendable (Delete) throws -> Void = { _ in }
    /// Awaited after a poll is recorded and before it's answered, so a test
    /// can stand in for a server that trickles its answer (#81). Sleeping
    /// here ends when the caller is cancelled, as a real read does.
    var pollGate: @Sendable (Poll) async throws -> Void = { _ in }
    /// The same for a clear or a delete.
    var sendGate: @Sendable (Clear) async throws -> Void = { _ in }

    var polls: [Poll] { lock.withLock { _polls } }
    var clears: [Clear] { lock.withLock { _clears } }
    var deletes: [Delete] { lock.withLock { _deletes } }
    var streams: [Stream] { lock.withLock { _streams } }
    var credentialsSeen: [NtfyCredentials?] { lock.withLock { _credentialsSeen } }

    var factory: NtfyAPIFactory {
        { server, credentials in
            self.lock.withLock { self._credentialsSeen.append(credentials) }
            return Client(stub: self, server: server.string, credentials: credentials)
        }
    }

    /// Sends an event on the newest stream (to `server`, if given).
    func send(_ event: NtfySubscription.Event, server: String? = nil) {
        let target = streams.last { server == nil || $0.server == server }
        target?.continuation.yield(event)
    }

    fileprivate func recordPoll(_ poll: Poll, _ receive: NtfyPollReceiver) async throws -> NtfyPollEnd {
        lock.withLock { _polls.append(poll) }
        try await pollGate(poll)
        let messages = try pollHandler(poll)
        let size = pollBatchSize ?? max(messages.count, 1)
        for start in stride(from: 0, to: max(messages.count, 1), by: size) {
            let batch = Array(messages.dropFirst(start).prefix(size))
            try await receive(NtfyPollBatch(messages: batch, droppedOldest: dropsOldest(poll)))
        }
        try pollFailure(poll)
        return NtfyPollEnd(isTruncated: truncates(poll))
    }

    fileprivate func recordClear(_ clear: Clear) async throws {
        lock.withLock { _clears.append(clear) }
        try await sendGate(clear)
        try clearHandler(clear)
    }

    fileprivate func recordDelete(_ delete: Delete) async throws {
        lock.withLock { _deletes.append(delete) }
        try await sendGate(delete)
        try deleteHandler(delete)
    }

    fileprivate func openStream(server: String, topics: [String]) -> AsyncStream<NtfySubscription.Event> {
        let (stream, continuation) = AsyncStream<NtfySubscription.Event>.makeStream()
        lock.withLock { _streams.append(Stream(server: server, topics: topics, continuation: continuation)) }
        return stream
    }

    struct Client: NtfyAPI {
        let stub: StubNtfyAPI
        let server: String
        let credentials: NtfyCredentials?

        func poll(topics: [String], since: NtfySince, receive: @escaping NtfyPollReceiver) async throws -> NtfyPollEnd {
            try await stub.recordPoll(Poll(server: server, topics: topics, since: since), receive)
        }

        func config() async throws -> NtfyServerConfig? {
            try stub.configHandler(server)
        }

        func verifyCredentials() async throws {
            try stub.verifyHandler(credentials)
        }

        func account() async throws -> NtfyAccount? {
            try stub.accountHandler(server, credentials)
        }

        func events(topics: [String]) -> AsyncStream<NtfySubscription.Event> {
            stub.openStream(server: server, topics: topics)
        }

        func clear(topic: String, sequenceID: String) async throws {
            try await stub.recordClear(Clear(server: server, topic: topic, sequenceID: sequenceID))
        }

        func delete(topic: String, sequenceID: String) async throws {
            try await stub.recordDelete(Delete(server: server, topic: topic, sequenceID: sequenceID))
        }
    }
}

/// A whole poll, for tests that don't care how it arrived. The app never
/// holds one (#114).
nonisolated struct CollectedPoll: Sendable {
    var batches: [[NtfyMessage]] = []
    var droppedOldest = false
    var isTruncated = false
    var messages: [NtfyMessage] { batches.flatMap(\.self) }
}

/// Gathers batches. An actor, because a receiver is `@Sendable`.
actor PollCollector {
    private(set) var poll = CollectedPoll()

    func add(_ batch: NtfyPollBatch) {
        poll.batches.append(batch.messages)
        poll.droppedOldest = batch.droppedOldest
    }

    func finish(_ end: NtfyPollEnd) -> CollectedPoll {
        poll.isTruncated = end.isTruncated
        return poll
    }
}

nonisolated extension NtfyClient {
    @discardableResult
    func poll(topics: [String], since: NtfySince = .all) async throws -> CollectedPoll {
        let collector = PollCollector()
        let end = try await poll(topics: topics, since: since) { await collector.add($0) }
        return await collector.finish(end)
    }

    /// `decodePoll` over a body cut into `chunkSize` pieces.
    static func decodePoll(
        _ body: Data, isTruncated: Bool, maxLines: Int = maxPollLines, chunkSize: Int = 16 << 10
    ) async throws -> CollectedPoll {
        let collector = PollCollector()
        let start = OSAllocatedUnfairLock(initialState: 0)
        let end = try await decodePoll(
            next: {
                start.withLock { start in
                    guard start < body.count else { return nil }
                    defer { start += chunkSize }
                    return body.subdata(in: start..<min(start + chunkSize, body.count))
                }
            },
            isTruncated: { isTruncated },
            maxLines: maxLines
        ) { await collector.add(NtfyPollBatch(messages: $0)) }
        return await collector.finish(end)
    }
}

/// A message (or a delete or clear) in the server's wire format, decoded
/// through the real `NtfyMessage` path.
nonisolated func ntfyEvent(
    _ id: String,
    topic: String = "alerts",
    event: String = "message",
    sequenceID: String? = nil,
    time: Int = 1_700_000_000,
    message: String? = "body"
) -> NtfyMessage {
    var json: [String: Any] = ["id": id, "time": time, "event": event, "topic": topic]
    if let sequenceID { json["sequence_id"] = sequenceID }
    if let message, event == "message" { json["message"] = message }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(NtfyMessage.self, from: data)
}

/// Waits for an asynchronous effect, such as a stream event being written,
/// to land. Fails the caller's expectation by returning false after
/// `timeout`, rather than hanging the suite.
@MainActor
func eventually(timeout: Duration = .seconds(2), _ condition: @MainActor () async throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return try await condition()
}
