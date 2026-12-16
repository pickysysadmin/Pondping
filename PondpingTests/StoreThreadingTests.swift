//
//  StoreThreadingTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// Pins that the store's work runs off the main thread (#4). Copied from
/// Pondscroll, where `@ModelActor` silently ran every store call on main (its
/// #94). Nothing else would catch a regression, because every store test still
/// passes when the store runs on main, only slower.
@Suite("Store threading")
struct StoreThreadingTests {

    @Test("A store built on the main actor runs off the main thread")
    func builtOnMain() async throws {
        let store = try makeTestStore()

        #expect(await store.runsOnMainThread() == false)
    }

    @Test("A store built off the main actor runs off the main thread")
    func builtDetached() async throws {
        let store = try await Task.detached { try makeTestStore() }.value

        #expect(await store.runsOnMainThread() == false)
    }

    /// #56: a context made in `init` was made on main, because a synchronous
    /// actor init runs on its caller's thread. SwiftData then logged
    /// "Unbinding from the main queue" on its first use off main.
    @Test("A store built on the main actor creates its context off the main thread")
    @MainActor
    func contextCreatedOffMain() async throws {
        let store = try makeTestStore()

        #expect(await store.contextWasCreatedOnMainThread == nil)
        _ = try await store.servers()
        #expect(await store.contextWasCreatedOnMainThread == false)
    }

    @Test("A long store call doesn't stall the main actor")
    func mainActorKeepsRunning() async throws {
        let store = try makeTestStore()

        // The store blocks its own thread for 200 ms, standing in for a large
        // fetch. On main, the heartbeat would see a ~200 ms gap.
        let gap = await longestMainActorGap {
            await store.block(for: 0.2)
        }

        #expect(gap < .milliseconds(100), "main actor stalled for \(gap)")
    }
}

private extension SwiftDataStore {
    func runsOnMainThread() -> Bool {
        // Touch the context so the check runs where real store work runs.
        _ = try? modelContext.fetchCount(FetchDescriptor<Message>())
        return Thread.isMainThread
    }

    func block(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}

/// The longest stretch the main actor went without running while `work` ran.
///
/// The heartbeat has to be running before the work starts. If the work blocks
/// main and the heartbeat starts with it, its first tick lands after the work
/// and reports ~2 ms, hiding the stall.
///
/// The flags live in a main-actor class rather than captured `var`s, which
/// Swift 6 warns about ("mutated after capture by sendable closure").
@MainActor
private func longestMainActorGap(_ work: () async -> Void) async -> Duration {
    final class Heartbeat {
        var longest = Duration.zero
        var running = true
        var started = false
    }
    let clock = ContinuousClock()
    let state = Heartbeat()
    let beat = Task { @MainActor in
        state.started = true
        var last = clock.now
        while state.running {
            try? await Task.sleep(for: .milliseconds(1))
            let now = clock.now
            state.longest = max(state.longest, now - last)
            last = now
        }
    }
    while !state.started { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(5))
    await work()
    state.running = false
    await beat.value
    return state.longest
}
