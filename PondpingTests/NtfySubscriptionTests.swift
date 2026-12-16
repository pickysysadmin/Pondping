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

    /// Records each backoff delay instead of sleeping through it.
    nonisolated private final class SleepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Duration] = []
        func record(_ value: Duration) { lock.withLock { values.append(value) } }
        var delays: [Duration] { lock.withLock { values } }
    }

    private func makeSubscription(since: NtfySince = .none, topic: String = "alerts", log: SleepLog) -> NtfySubscription {
        let client = NtfyClient(server: server, session: StubURLProtocol.makeSession())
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
        StubURLProtocol.install { _ in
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
        let events = await collect(makeSubscription(log: log), messages: 2)

        let ids = events.compactMap { event -> String? in
            if case .message(let message) = event { message.id } else { nil }
        }
        #expect(ids == ["m1", "m2"])
        #expect(StubURLProtocol.requests.count == 1, "keepalives must not cause a reconnect")
        if case .connected = events.first {} else {
            Issue.record("the first event should be .connected, got \(String(describing: events.first))")
        }
    }

    @Test("A dropped connection reconnects with since=<last ID>, so nothing is missed")
    func reconnectsAfterDrop() async throws {
        StubURLProtocol.installSequence([
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")], then: .networkConnectionLost),
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m2")], then: .networkConnectionLost),
        ])
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let events = await collect(makeSubscription(log: log), messages: 2)

        let ids = events.compactMap { event -> String? in
            if case .message(let message) = event { message.id } else { nil }
        }
        #expect(ids == ["m1", "m2"])

        let requests = StubURLProtocol.requests
        try #require(requests.count >= 2)
        #expect(requests[0].queryValue("since") == nil)
        #expect(requests[1].queryValue("since") == "m1")

        let disconnects = events.filter { if case .disconnected = $0 { true } else { false } }
        #expect(disconnects.count == 1)
        #expect(log.delays == [.seconds(1)])
    }

    @Test("A drop before any message resumes from the open event's server time")
    func reconnectsFromOpenTime() async throws {
        StubURLProtocol.installSequence([
            .stream([Fixture.line("ntfy-event-open")], then: .networkConnectionLost),
            .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")], then: .networkConnectionLost),
        ])
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(log: SleepLog()), messages: 1)

        let requests = StubURLProtocol.requests
        try #require(requests.count >= 2)
        // ntfy-event-open.json has time 1700000000.
        #expect(requests[1].queryValue("since") == "1700000000")
    }

    /// X-41f8b4cc49 (#46): an `open` time near `Int64.max` decodes to a
    /// `Date` of 2^63, and building `since=` from it trapped at the reconnect.
    @Test("X-41f8b4cc49: an open event's time near Int64.max reconnects instead of crashing (#46)")
    func openTimeNearInt64MaxReconnects() async throws {
        let open = Data(#"{"id":"o","time":9223372036854775807,"event":"open","topic":"alerts"}"#.utf8 + [0x0A])
        StubURLProtocol.installSequence([
            .stream([open]),
            .stream([open, Self.messageLine("m1")]),
        ])
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(log: SleepLog()), messages: 1)

        let requests = StubURLProtocol.requests
        try #require(requests.count >= 2)
        #expect(requests[1].queryValue("since") == "9223372036854775807")
    }

    @Test("An explicit since marker is used on the first connection")
    func initialSince() async throws {
        StubURLProtocol.install { _ in .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m9")]) }
        defer { StubURLProtocol.reset() }

        _ = await collect(makeSubscription(since: .id("m8"), log: SleepLog()), messages: 1)
        #expect(StubURLProtocol.requests.first?.queryValue("since") == "m8")
    }

    @Test("Failures that never get as far as open back off exponentially")
    func backsOffWhileDown() async throws {
        let counter = LockedCounter()
        StubURLProtocol.install { request in
            // Counted on this test's own topic only. A subscription from an
            // earlier test, cancelled while its zero-length sleep was ending,
            // can still send one reconnect into this handler, and counting it
            // used up one of the five failures (seen flaking in #6).
            guard request.path.hasPrefix("/backoff-only/") else { return .status(502) }
            // Five failures, then a server that answers.
            return counter.next() < 5
                ? .status(502)
                : .stream([Fixture.line("ntfy-event-open"), Self.messageLine("m1")])
        }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        _ = await collect(makeSubscription(topic: "backoff-only", log: log), messages: 1)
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
        StubURLProtocol.install { _ in .status(401) }
        defer { StubURLProtocol.reset() }

        let log = SleepLog()
        let events = await collect(makeSubscription(log: log), messages: 1)

        #expect(events.count == 1)
        if case .failed(let error) = events.first {
            #expect(error == .unauthorized(status: 401))
        } else {
            Issue.record("expected .failed, got \(events)")
        }
        #expect(StubURLProtocol.requests.count == 1)
        #expect(log.delays.isEmpty)
    }

    @Test("Cancelling the consumer closes the connection and ends the stream")
    func cancellation() async throws {
        StubURLProtocol.install { _ in .stream([Fixture.line("ntfy-event-open")], then: .networkConnectionLost) }
        defer { StubURLProtocol.reset() }

        let client = NtfyClient(server: server, session: StubURLProtocol.makeSession())
        var subscription = NtfySubscription(client: client, topics: ["alerts"])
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
