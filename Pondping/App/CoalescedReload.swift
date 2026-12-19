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
/// don't need to wait (the stream) fire it and move on. `request()` is the
/// same without a waiting task at all.
///
/// **Spacing (#70, F-8bc93b04f3).** With a `minimumInterval`, a run starts
/// no sooner than that after the previous one ended. Folding alone isn't
/// enough for a caller anyone can trigger: the extension's Darwin signal can
/// be posted by any process, as fast as it likes, and folded runs back to
/// back still kept the main actor reloading for as long as it went on.
@MainActor
final class CoalescedReload {

    private let work: @MainActor () async -> Void
    private let minimumInterval: Duration
    private let sleep: @MainActor (Duration) async -> Void
    private let clock = ContinuousClock()
    private var lastFinished: ContinuousClock.Instant?

    /// Bumped by every call. A run covers every generation requested before
    /// it started.
    private var requested = 0
    private var started = 0
    private var isRunning = false
    private var waiters: [(generation: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// How many times `work` has run, for tests.
    private(set) var runs = 0

    /// `sleep` is injected so the tests can see the spacing without waiting
    /// it out.
    init(
        minimumInterval: Duration = .zero,
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        _ work: @escaping @MainActor () async -> Void
    ) {
        self.minimumInterval = minimumInterval
        self.sleep = sleep
        self.work = work
    }

    func callAsFunction() async {
        let generation = enqueue()
        await withCheckedContinuation { continuation in
            waiters.append((generation, continuation))
        }
    }

    /// Asks for a run and returns at once, leaving nothing suspended. For a
    /// caller that may fire many times and needn't see the result (#70).
    func request() {
        _ = enqueue()
    }

    private func enqueue() -> Int {
        requested += 1
        if !isRunning {
            isRunning = true
            Task { await drain() }
        }
        return requested
    }

    private func drain() async {
        while started < requested {
            if let lastFinished, minimumInterval > .zero {
                let wait = lastFinished + minimumInterval - clock.now
                if wait > .zero { await sleep(wait) }
            }
            let covering = requested
            started = covering
            runs += 1
            await work()
            lastFinished = clock.now
            let done = waiters.filter { $0.generation <= covering }
            waiters.removeAll { $0.generation <= covering }
            for waiter in done { waiter.continuation.resume() }
        }
        isRunning = false
    }
}

