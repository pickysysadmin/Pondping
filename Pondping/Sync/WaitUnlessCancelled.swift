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
/// whether anyone else wants the result.
@MainActor
func waitUnlessCancelled(for work: Task<Void, Never>) async {
    let (finished, continuation) = AsyncStream<Void>.makeStream()
    Task {
        await work.value
        continuation.finish()
    }
    // Nothing is ever yielded. The loop ends when the stream finishes, or
    // when this task is cancelled.
    for await _ in finished {}
}
