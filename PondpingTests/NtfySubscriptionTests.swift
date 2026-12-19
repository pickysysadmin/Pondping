//
//  NtfySubscriptionTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// `NtfySubscription` keeps a stream alive through keepalives and dropped
/// connections, resumes without gaps, and gives up only when retrying can't
/// help (#3).
@Suite("ntfy subscription", .serialized)
struct NtfySubscriptionTests {

    private let server = try! NtfyServerURL("https://ntfy.example.com")

    /// Starts a stub generation of this test's own (#60).
    init() { StubURLProtocol.reset() }

    /// Records each backoff delay instead of sleeping through it.
    nonisolated private final class SleepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Duration] = []
        func record(_ value: Duration) { lock.withLock { values.append(value) } }
        var delays: [Duration] { lock.withLock { values } }
    }

    /// Installs `handler` for requests on `topic` only, and answers any other
    /// request with a 502 it never sees.
    ///
    /// A subscription an earlier test cancelled can still send one more
    /// request after that test has ended. The tests' sleep is zero-length, so
    /// the loop can be starting its next connection when the cancel lands,
    /// and that request reaches whichever handler is installed by then. It
    /// used up one of `backsOffWhileDown`'s five failures in #6, and was the
    /// first request `initialSince` read in #59. So each test subscribes on
    /// a topic of its own, and serves and counts only that topic. In the app
    /// the sleep is a real backoff of at least a second, cancellation throws
    /// out of it, and the loop exits without reconnecting, so the leak is the
    /// tests' zero-length sleep, not an app bug.
    nonisolated private static func serve(_ topic: String, _ handler: @escaping StubURLProtocol.Handler) {
        StubURLProtocol.install { request in
            request.path.hasPrefix("/\(topic)/") ? handler(request) : .status(502)
        }
    }

    /// `StubURLProtocol.installSequence`, advanced only by requests on
    /// `topic`, so a leftover request can't use up an exchange (#59).
    nonisolated private static func serve(_ topic: String, sequence exchanges: [StubExchange]) {
        let counter = LockedCounter()
        serve(topic) { _ in exchanges[min(counter.next(), exchanges.count - 1)] }
    }

    /// The requests made on `topic`, leaving out any leftover from an
    /// earlier test (#6, #59).
    nonisolated private static func requests(on topic: String) -> [RecordedRequest] {
        StubURLProtocol.requests.filter { $0.path.hasPrefix("/\(topic)/") }
    }

    private func makeSubscription(
        since: NtfySince = .none,
        topic: String,
        log: SleepLog,
        bufferLimit: Int = NtfyClient.maxBufferedStreamLines
    ) -> NtfySubscription {
        var client = NtfyClient(server: server, session: StubURLProtocol.makeSession())
        client.streamBufferLimit = bufferLimit
        var subscription = NtfySubscription(client: client, topics: [topic], since: since)
        subscription.sleep = { log.record($0) }
        return subscription
    }

    /// A message line with a given ID, as the server would write it.
    nonisolated private static func messageLine(_ id: String, time: Int = 1_700_000_100) -> Data {
        Data(#"{"id":"\#(id)","time":\#(time),"event":"message","topic":"alerts","message":"\#(id)"}"#.utf8 + [0x0A])
    }

    /// Collects events until `limit` messages have arrived or the stream ends,
    /// then cancels.
    private func collect(_ subscription: NtfySubscription, messages limit: Int) async -> [NtfySubscription.Event] {
        var events: [NtfySubscription.Event] = []
        var count = 0
        for await event in subscription.events() {
            events.append(event)
            if case .message = event {
                count += 1
                if count == limit { break }
            }
        }
        return events
    }

    @Test("Keepalives keep the stream going and never surface as messages")
    func survivesKeepalives() async throws {
        let topic = "keepalives-only"
        Self.serve(topic) { _ in
            .stream([
                Fixture.line("ntfy-event-open"),
                Fixture.line("ntfy-event-keepalive"),
                Fixture.line("ntfy-event-keepalive"),
                Self.messageLine("m1"),
                Fixture.line("ntfy-event-keepalive"),
                Self.messageLine("m2"),
            ], then: .timedOut)
        }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let events = await collect(makeSubscription(topic: topic, log: log), messages: 2)

        let ids = events.compactMap { event -> String? in
            if case .message(let message) = event { message.id } else { nil }
        }
        #expect(ids == ["m1", "m2"])
        #expect(Self.requests(on: topic).count == 1, "keepalives must not cause a reconnect")
        if case .connected = events.first {} else {
            Issue.record("the first event should be .connected, got \(String(describing: events.first))")
        }
    }

    @Test("A dropped connection reconnects with since=<last ID>, so nothing is missed")
    func reconnectsAfterDrop() async throws {
        let topic = "drop-only"
        Self.serve(topic, sequence: [
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")], then: .networkConnectionLost),
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m2")], then: .networkConnectionLost),
        ])
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let events = await collect(makeSubscription(topic: topic, log: log), messages: 2)

        let ids = events.compactMap { event -> String? in
            if case .message(let message) = event { message.id } else { nil }
        }
        #expect(ids == ["m1", "m2"])

        let requests = Self.requests(on: topic)
        try #require(requests.count >= 2)
        #expect(requests[0].queryValue("since") == nil)
        #expect(requests[1].queryValue("since") == "m1")

        let disconnects = events.filter { if case .disconnected = $0 { true } else { false } }
        #expect(disconnects.count == 1)
        #expect(log.delays == [.seconds(1)])
    }

    @Test("A drop before any message resumes from the open event's server time")
    func reconnectsFromOpenTime() async throws {
        let topic = "open-time-only"
        Self.serve(topic, sequence: [
            .stream([Fixture.line("ntfy-event-open")], then: .networkConnectionLost),
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")], then: .networkConnectionLost),
        ])
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(topic: topic, log: SleepLog()), messages: 1)

        let requests = Self.requests(on: topic)
        try #require(requests.count >= 2)
        // ntfy-event-open.json has time 1700000000.
        #expect(requests[1].queryValue("since") == "1700000000")
    }

    /// X-41f8b4cc49 (#46): an `open` time near `Int64.max` decodes to a
    /// `Date` of 2^63, and building `since=` from it trapped at the reconnect.
    @Test("X-41f8b4cc49: an open event's time near Int64.max reconnects instead of crashing (#46)")
    func openTimeNearInt64MaxReconnects() async throws {
        let open = Data(#"{"id":"o","time":9223372036854775807,"event":"open","topic":"alerts"}"#.utf8 + [0x0A])
        let topic = "open-time-max-only"
        Self.serve(topic, sequence: [
            .stream([open]),
            .stream([open, Self.messageLine("m1")]),
        ])
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(topic: topic, log: SleepLog()), messages: 1)

        let requests = Self.requests(on: topic)
        try #require(requests.count >= 2)
        #expect(requests[1].queryValue("since") == "9223372036854775807")
    }

    @Test("An explicit since marker is used on the first connection")
    func initialSince() async throws {
        // Read on this test's own topic: a leftover reconnect from an earlier
        // test, carrying that test's since=m1, was once the first request
        // here (#59, see `serve`).
        let topic = "since-only"
        Self.serve(topic) { _ in .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m9")]) }
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(since: .id("m8"), topic: topic, log: SleepLog()), messages: 1)
        #expect(Self.requests(on: topic).first?.queryValue("since") == "m8")
    }

    @Test("Failures that never get as far as open back off exponentially")
    func backsOffWhileDown() async throws {
        let counter = LockedCounter()
        // Counted on this test's own topic only (#6, see `serve`).
        let topic = "backoff-only"
        Self.serve(topic) { _ in
            // Five failures, then a server that answers.
            counter.next() < 5
                ? .status(502)
                : .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")])
        }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        _ = await collect(makeSubscription(topic: topic, log: log), messages: 1)
        // The first five only. The stub's stream ends after `m1`, and the
        // subscription can log its next reconnect (1 s again, since `open`
        // reset the backoff) before `collect` cancels it.
        #expect(Array(log.delays.prefix(5)) == [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16)])
    }

    @Test("The backoff doubles, caps at a minute, and never overflows")
    func backoffSchedule() {
        let backoff = NtfyBackoff()
        #expect((0...7).map(backoff.delay(forAttempt:)) == [
            .seconds(1), .seconds(2), .seconds(4), .seconds(8),
            .seconds(16), .seconds(32), .seconds(60), .seconds(60),
        ])
        #expect(backoff.delay(forAttempt: 10_000) == .seconds(60))
    }

    @Test("Refused credentials end the subscription instead of retrying forever")
    func stopsOnUnauthorized() async throws {
        let topic = "unauthorized-only"
        Self.serve(topic) { _ in .status(401) }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let events = await collect(makeSubscription(topic: topic, log: log), messages: 1)

        #expect(events.count == 1)
        if case .failed(let error) = events.first {
            #expect(error == .unauthorized(status: 401))
        } else {
            Issue.record("expected .failed, got \(events)")
        }
        #expect(Self.requests(on: topic).count == 1)
        #expect(log.delays.isEmpty)
    }

    // THREAT-MODEL I3
    /// F-8460456293 (#70): a server can write lines far faster than sync
    /// stores them, and used to fill two unbounded buffers. Now the stream
    /// holds `streamBufferLimit` lines, and past that reconnects from the
    /// last message the consumer took. This server writes 40 messages at
    /// once on every connection, replaying from `since=` as ntfy does, to a
    /// consumer that stops for a while after `open` as sync does for its
    /// catch-up. Every message must arrive once, in order, over more than
    /// one connection, with no backoff and no `.disconnected` in between.
    @Test("F-8460456293: a flood faster than the consumer reconnects from the last message taken, losing none")
    func f_8460456293_floodReconnectsFromLastTaken() async throws {
        let topic = "flood-only"
        let total = 40
        Self.serve(topic) { request in
            let since = request.queryValue("since").flatMap { Int($0.dropFirst()) } ?? 0
            let lines = [Fixture.line("ntfy-event-open")] + (since + 1 ... total).map { Self.messageLine("m\($0)") }
            return .stream(lines, then: .timedOut)
        }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let subscription = makeSubscription(topic: topic, log: log, bufferLimit: 4)
        var events: [NtfySubscription.Event] = []
        var ids: [String] = []
        var hasPaused = false
        for await event in subscription.events() {
            events.append(event)
            if case .connected = event, !hasPaused {
                // Sync's catch-up poll: long enough for the stream to fill.
                hasPaused = true
                try await Task.sleep(for: .milliseconds(300))
            }
            if case .message(let message) = event {
                ids.append(message.id)
                if ids.count == total { break }
            }
        }

        #expect(ids == (1 ... total).map { "m\($0)" })
        let requests = Self.requests(on: topic)
        #expect(requests.count >= 2, "the first connection should have overflowed")
        // Each reconnect resumed from the last message handed on before it.
        var lastTaken: String?
        var connection = 0
        for event in events {
            switch event {
            case .connected:
                if connection < requests.count {
                    #expect(requests[connection].queryValue("since") == lastTaken, "connection \(connection)")
                }
                connection += 1
            case .message(let message):
                lastTaken = message.id
            default:
                Issue.record("an overflow isn't a failure: got \(event)")
            }
        }
        #expect(log.delays.isEmpty, "an overflow after progress reconnects without a backoff")
    }

    @Test("Cancelling the consumer closes the connection and ends the stream")
    func cancellation() async throws {
        let topic = "cancel-only"
        Self.serve(topic) { _ in .stream([Fixture.line("ntfy-event-open")], then: .networkConnectionLost) }
        defer { StubURLProtocol.reset() }

        let client = NtfyClient(server: server, session: StubURLProtocol.makeSession())
        var subscription = NtfySubscription(client: client, topics: [topic])
        // A sleep that only ends by cancellation, like the real one.
        subscription.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }

        let task = Task {
            var seen = 0
            for await _ in subscription.events() { seen += 1 }
            return seen
        }
        // Let it connect and fail once, then cancel while it waits to retry.
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let seen = await task.value
        #expect(seen >= 1)
    }
}
