//
//  WaitUnlessCancelled.swift
//  Pondping
//

import Foundation

/// Waits for `work`, but returns as soon as the caller is cancelled (#89).
///
/// `await work.value` ignores the caller's cancellation, and so does a
/// `CheckedContinuation`. Background refresh awaits work that the app in
/// front may share (a refresh, an outbox drain, the push registration), and
/// iOS counts its task as finished only when the handler returns. This lets
/// the handler return on time without stopping the work for anyone else.
///
/// `work` isn't cancelled: that's the caller's decision, since only it knows
/// whether anyone else wants the result. The same goes for `limit`, after
/// which this returns with the work still running (#102).
@MainActor
func waitUnlessCancelled(for work: Task<Void, Never>, atMost limit: Duration? = nil) async {
    let (finished, continuation) = AsyncStream<Void>.makeStream()
    Task {
        await work.value
        continuation.finish()
    }
    let timer = limit.map { limit in
        Task {
            try? await Task.sleep(for: limit)
            continuation.finish()
        }
    }
    defer { timer?.cancel() }
    // Nothing is ever yielded. The loop ends when the stream finishes, or
    // when this task is cancelled.
    for await _ in finished {}
}
