//
//  Deadline.swift
//  Pondping
//

import Foundation

/// Runs `operation`, and cancels it if it hasn't finished within `limit`
/// (#81).
///
/// Work that visits servers one after another (catch-up, the outbox drain,
/// the attachment sweep) or holds one app-wide slot (the push check) let one
/// slow server hold up every other: a trickled response never trips the idle
/// timeout. `boundedData`'s own deadline caps each request; this caps a step
/// made of several, such as one server's catch-up across all its topics.
///
/// Throws `URLError(.timedOut)` when the deadline wins, so callers that
/// already treat a timeout as "unreachable, try later" need no new case.
/// The operation is cancelled and awaited before this returns, so it must
/// end when cancelled, as every `URLSession` read here does. An operation
/// that ignores cancellation would hold this just as long as before.
///
/// - Parameter sleep: stands in for the clock in tests.
nonisolated func withDeadline<T: Sendable>(
    _ limit: Duration,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: DeadlineRace<T>.self) { group in
        group.addTask { .finished(try await operation()) }
        group.addTask {
            try await sleep(limit)
            return .expired
        }
        defer { group.cancelAll() }
        switch try await group.next() {
        case .finished(let value):
            return value
        case .expired, nil:
            throw URLError(.timedOut)
        }
    }
}

nonisolated private enum DeadlineRace<T: Sendable>: Sendable {
    case finished(T)
    case expired
}
