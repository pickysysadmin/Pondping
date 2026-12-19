//
//  NtfySubscription.swift
//  Pondping
//

import Foundation

/// How long to wait before reconnect attempt `n` (zero-based): doubling from
/// `initial`, capped at `maximum`.
///
/// No jitter. One device holds one stream per server, so there's no herd of
/// clients to spread out, and a deterministic schedule is one the tests can
/// assert.
nonisolated struct NtfyBackoff: Sendable, Equatable {
    var initial: Duration = .seconds(1)
    var maximum: Duration = .seconds(60)

    func delay(forAttempt attempt: Int) -> Duration {
        // Past 2^6 the cap has long since won. Stopping there keeps the
        // multiplication from overflowing on a very long outage.
        let factor = 1 << min(max(attempt, 0), 6)
        return min(initial * factor, maximum)
    }
}

/// A live subscription to one or more topics on one server, kept open across
/// keepalives and dropped connections (#3). Pondping holds one while the app
/// is in the foreground (#6).
///
/// After a drop it reconnects with `since=<last message ID>`, so nothing
/// published during the gap is missed. If no message has arrived yet, it uses
/// the time of the `open` event instead, which is the server's clock, so the
/// device's clock being off doesn't matter.
///
/// Events are delivered on an `AsyncStream`, which ends when the consuming
/// task is cancelled or when the failure is one retrying can't fix (a refused
/// credential, an invalid topic).
///
/// **Pulled, not pushed (#70, F-8460456293).** The stream does its work only
/// when the consumer asks for the next event, so it holds nothing for a
/// consumer that's busy. It used to run in a task of its own and push every
/// message into an unbounded buffer while sync stored them one at a time, so
/// a server sending faster than that grew memory without limit. Now the only
/// buffer is `NtfyClient.stream`'s, which is bounded. When it fills, that
/// connection ends with `streamOverflow` and the next pull reconnects from the
/// last message the consumer took, at once and without a `.disconnected`:
/// nothing was wrong with the connection, and the consumer's own pace sets
/// how often it happens.
nonisolated struct NtfySubscription: Sendable {

    nonisolated enum Event: Sendable {
        /// The server sent `open`: the connection is up. The backoff resets.
        case connected
        /// Any event that isn't `open` or `keepalive`: a message, or a delete
        /// or clear for one.
        case message(NtfyMessage)
        /// The connection failed or ended. Reconnecting after `retryIn`.
        case disconnected(any Error, retryIn: Duration)
        /// Retrying can't help (see `NtfyError.isRetryable`). The stream ends
        /// after this.
        case failed(NtfyError)
    }

    let client: NtfyClient
    let topics: [String]
    let since: NtfySince
    var backoff = NtfyBackoff()
    /// Injected so tests run the reconnect schedule without waiting it out.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    init(client: NtfyClient, topics: [String], since: NtfySince = .none) {
        self.client = client
        self.topics = topics
        self.since = since
    }

    func events() -> AsyncStream<Event> {
        let pump = Pump(self)
        return AsyncStream(unfolding: { await pump.next() })
    }

    /// The reconnect loop, run a step at a time as the consumer pulls.
    ///
    /// An actor, because `AsyncStream(unfolding:)` needs a `Sendable` closure
    /// and the loop's state (the marker, the attempt count, the open
    /// connection) changes across suspensions. Only one consumer pulls, so
    /// it's never reentered in practice.
    private actor Pump {
        private let subscription: NtfySubscription
        private var marker: NtfySince
        private var attempt = 0
        private var connection: AsyncThrowingStream<NtfyMessage, any Error>.Iterator?
        /// Whether this connection has handed on a message, which is what
        /// makes an overflow progress rather than a server looping us.
        private var deliveredOnConnection = false
        /// The backoff still to wait before the next connection.
        private var pendingDelay: Duration?
        private var isFinished = false

        init(_ subscription: NtfySubscription) {
            self.subscription = subscription
            self.marker = subscription.since
        }

        func next() async -> Event? {
            while !isFinished, !Task.isCancelled {
                if connection == nil {
                    if let delay = pendingDelay {
                        pendingDelay = nil
                        do {
                            try await subscription.sleep(delay)
                        } catch {
                            break
                        }
                        if Task.isCancelled { break }
                    }
                    connection = subscription.client.stream(topics: subscription.topics, since: marker).makeAsyncIterator()
                    deliveredOnConnection = false
                }

                let failure: any Error
                do {
                    // Out and back in: an actor's stored iterator can't be
                    // advanced in place across the `await`.
                    var iterator = connection
                    let next = try await iterator?.next(isolation: self)
                    connection = iterator
                    if let message = next {
                        switch message.event {
                        case .open:
                            attempt = 0
                            if case .none = marker { marker = .time(message.time) }
                            return .connected
                        case .keepalive:
                            continue
                        default:
                            // Moved only as a message is handed on, so a
                            // reconnect never skips one still in a buffer.
                            marker = .id(message.id)
                            deliveredOnConnection = true
                            return .message(message)
                        }
                    }
                    failure = NtfyError.streamEnded
                } catch {
                    failure = error
                }
                connection = nil

                if Task.isCancelled || failure is CancellationError { break }
                // The consumer fell behind (#70). It has just asked for more,
                // so it's ready: reconnect now from the marker. An overflow
                // before any message was taken (keepalives only) is the
                // server's doing, and waits out the backoff like a failure.
                if failure as? NtfyError == .streamOverflow, deliveredOnConnection { continue }
                if let ntfyError = failure as? NtfyError, !ntfyError.isRetryable {
                    isFinished = true
                    return .failed(ntfyError)
                }

                let delay = subscription.backoff.delay(forAttempt: attempt)
                attempt += 1
                pendingDelay = delay
                return .disconnected(failure, retryIn: delay)
            }
            isFinished = true
            connection = nil
            return nil
        }
    }
}
