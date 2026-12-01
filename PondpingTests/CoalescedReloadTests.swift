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
