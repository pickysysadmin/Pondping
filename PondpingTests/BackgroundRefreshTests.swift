//
//  BackgroundRefreshTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Background refresh when iOS's time runs out, which SwiftUI reports by
/// cancelling the task (#89).
@MainActor
@Suite("Background refresh")
struct BackgroundRefreshTests {

    @Test("Every step runs, in order")
    func runsEveryStep() async {
        var ran: [Int] = []
        await BackgroundRefresh(steps: [
            .stopping { ran.append(1) },
            .leaving { ran.append(2) },
            .stopping { ran.append(3) },
        ]).run()
        #expect(ran == [1, 2, 3])
    }

    @Test("Out of time, a stopping step is cancelled and awaited, and no later step starts",
          .timeLimit(.minutes(1)))
    func stopsBetweenSteps() async {
        var started = false
        var finished = false
        var ranLater = false
        let refresh = BackgroundRefresh(steps: [
            .stopping {
                started = true
                try? await Task.sleep(for: .seconds(3600))
                finished = true
            },
            .leaving { ranLater = true },
        ])

        let task = Task { await refresh.run() }
        #expect(await eventually { started })
        task.cancel()
        await task.value

        #expect(finished)
        #expect(!ranLater)
    }

    @Test("Out of time, a step that ignores cancellation doesn't hold up the return",
          .timeLimit(.minutes(1)))
    func leavesSharedWork() async {
        var release: CheckedContinuation<Void, Never>?
        var finished = false
        var ranLater = false
        let refresh = BackgroundRefresh(steps: [
            .leaving {
                await withCheckedContinuation { release = $0 }
                finished = true
            },
            .stopping { ranLater = true },
        ])

        let task = Task { await refresh.run() }
        #expect(await eventually { release != nil })
        task.cancel()
        await task.value

        #expect(!finished)
        #expect(!ranLater)
        release?.resume()
        #expect(await eventually { finished }, "the work itself carries on")
    }

    @Test("X-53176fffbf: a step with a limit lets the next one start, and carries on (#102)", .timeLimit(.minutes(1)))
    func x_53176fffbf_limitedStepDoesNotHoldUpTheNext() async {
        var release: CheckedContinuation<Void, Never>?
        var finished = false
        var ranLater = false
        await BackgroundRefresh(steps: [
            .leaving(atMost: .milliseconds(100)) {
                await withCheckedContinuation { release = $0 }
                finished = true
            },
            .stopping { ranLater = true },
        ]).run()

        #expect(ranLater)
        #expect(!finished)
        release?.resume()
        #expect(await eventually { finished })
    }
}
