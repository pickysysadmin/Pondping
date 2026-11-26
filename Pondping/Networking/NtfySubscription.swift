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
        AsyncStream { continuation in
            let task = Task {
                var marker = since
                var attempt = 0

                while !Task.isCancelled {
                    let failure: any Error
                    do {
                        for try await message in client.stream(topics: topics, since: marker) {
                            switch message.event {
                            case .open:
                                attempt = 0
                                if case .none = marker { marker = .time(message.time) }
                                continuation.yield(.connected)
                            case .keepalive:
                                continue
                            default:
                                marker = .id(message.id)
                                continuation.yield(.message(message))
                            }
                        }
                        failure = NtfyError.streamEnded
                    } catch {
                        failure = error
                    }

                    if Task.isCancelled || failure is CancellationError { break }
                    if let ntfyError = failure as? NtfyError, !ntfyError.isRetryable {
                        continuation.yield(.failed(ntfyError))
                        break
                    }

                    let delay = backoff.delay(forAttempt: attempt)
                    attempt += 1
                    continuation.yield(.disconnected(failure, retryIn: delay))
                    do {
                        try await sleep(delay)
                    } catch {
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
