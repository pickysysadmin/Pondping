//
//  CoalescedReloadTests.swift
//  PondpingTests
//

import Testing
@testable import Pondping

/// `CoalescedReload` (#17): a burst of store changes costs one or two
/// reloads, and a caller that awaits still sees its own write.
@Suite("Coalesced reload")
struct CoalescedReloadTests {

    @Test("One call runs the work once, and returns after it")
    func single() async {
        let state = WriteLog()
        let reload = CoalescedReload { state.written = 1 }
        await reload()
        #expect(state.written == 1)
        #expect(reload.runs == 1)
    }

    @Test("Calls during a run share one run after it")
    func burst() async {
        let gate = Gate()
        let reload = CoalescedReload { await gate.wait() }
        let first = Task { await reload() }
        // The first run is now parked on the gate.
        await Task.yield()
        let burst = (0..<20).map { _ in Task { await reload() } }
        await Task.yield()
        gate.open()
        await first.value
        for call in burst { await call.value }
        #expect(reload.runs == 2)
    }

    @Test("A caller returns only after a run that started after it called")
    func seesItsWrite() async {
        let gate = Gate()
        let state = WriteLog()
        let reload = CoalescedReload {
            state.seen.append(state.written)
            await gate.wait()
        }
        let first = Task { await reload() }
        // Until the first run has begun, not a single yield: on a busy
        // simulator one yield wasn't always enough, the write landed first,
        // and the run saw [1, 1] (#26).
        while state.seen.isEmpty { await Task.yield() }
        // A write after the first run began: that run can't have seen it.
        state.written = 1
        let second = Task { await reload() }
        await Task.yield()
        gate.open()
        await first.value
        await second.value
        #expect(state.seen == [0, 1])
    }

    /// F-8bc93b04f3 (#70): any process can post the extension's Darwin
    /// signal, and each post started a full reload of its own. Through
    /// `request()` a flood costs the run under way plus one, and leaves no
    /// task waiting.
    @Test("F-8bc93b04f3: a flood of requests during a run costs one more run and leaves nothing waiting")
    func f_8bc93b04f3_requestsFold() async {
        let gate = Gate()
        let reload = CoalescedReload { await gate.wait() }
        reload.request()
        while reload.runs == 0 { await Task.yield() }
        for _ in 0 ..< 1_000 { reload.request() }
        gate.open()
        // Called before the first run has resumed, so it joins the flood;
        // once it's back, that single run has been and gone.
        await reload()
        #expect(reload.runs == 2, "the first run, then one for the flood and this call together")
    }

    /// F-8bc93b04f3 (#70): folding alone still let a steady stream of posts
    /// keep the main actor reloading back to back. With a minimum interval
    /// each run waits out the rest of it after the last one ended.
    @Test("F-8bc93b04f3: runs are spaced by the minimum interval, and the first isn't delayed")
    func f_8bc93b04f3_minimumInterval() async {
        let sleeps = SleepLog()
        let reload = CoalescedReload(minimumInterval: .seconds(1), sleep: { sleeps.values.append($0) }) {}
        await reload()
        #expect(sleeps.values.isEmpty, "the first run starts at once")

        for _ in 0 ..< 100 { reload.request() }
        await reload()
        #expect(reload.runs == 2, "the flood and the awaited call share one run")
        #expect(sleeps.values.count == 1)
        if let wait = sleeps.values.first {
            #expect(wait > .milliseconds(500) && wait <= .seconds(1), "waited \(wait)")
        }
    }
}

/// The waits a `CoalescedReload` asked for, without waiting them out.
@MainActor
private final class SleepLog {
    var values: [Duration] = []
}

/// What the store held, and what each run saw of it.
@MainActor
private final class WriteLog {
    var written = 0
    var seen: [Int] = []
}

/// Holds every run until it's opened, then lets all of them through.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}
