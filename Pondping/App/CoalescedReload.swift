//
//  CoalescedReload.swift
//  Pondping
//

import Foundation

/// Runs the app's reload-after-a-store-change at most once at a time, and
/// folds the calls that arrive while it runs into a single run after it (#17).
///
/// **Why.** Every store change reloads both panes, the badge and the relay's
/// hash set (`AppEnvironment`). A live stream used to pay that once per
/// message, back to back, so a burst of a hundred messages was a hundred full
/// reloads: a 500-row fetch with its markdown parsing each time
/// (`PerformanceTests`' "reload both panes"). Now the burst costs the reload
/// that was running plus one more.
///
/// **What a caller still gets.** `callAsFunction()` returns once a reload that
/// *started after the call* has finished, so a caller that wrote to the store
/// and awaits this still sees its write in the panes, as before. Callers that
/// don't need to wait (the stream) fire it and move on.
@MainActor
final class CoalescedReload {

    private let work: @MainActor () async -> Void

    /// Bumped by every call. A run covers every generation requested before
    /// it started.
    private var requested = 0
    private var started = 0
    private var isRunning = false
    private var waiters: [(generation: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// How many times `work` has run, for tests.
    private(set) var runs = 0

    init(_ work: @escaping @MainActor () async -> Void) {
        self.work = work
    }

    func callAsFunction() async {
        requested += 1
        let generation = requested
        if !isRunning {
            isRunning = true
            Task { await drain() }
        }
        await withCheckedContinuation { continuation in
            waiters.append((generation, continuation))
        }
    }

    private func drain() async {
        while started < requested {
            let covering = requested
            started = covering
            runs += 1
            await work()
            let done = waiters.filter { $0.generation <= covering }
            waiters.removeAll { $0.generation <= covering }
            for waiter in done { waiter.continuation.resume() }
        }
        isRunning = false
    }
}

