//
//  BackgroundRefresh.swift
//  Pondping
//

import Foundation
#if os(iOS)
import BackgroundTasks
#endif

/// Catch-up while the app isn't open (#13).
///
/// ntfy.sh topics, and servers not pointed at the relay, get no push at all,
/// so this is the only way they move without the app in front. For relay
/// topics it's a safety net: a push the device never got (offline, a relay
/// hiccup, a token APNs had dropped) is fetched here rather than on the next
/// launch. It's the same `?since=` catch-up pull-to-refresh runs (#6).
///
/// `BGAppRefreshTask` on iOS and iPadOS, which iOS runs when it judges best
/// (roughly as often as the reader opens the app), so `interval` is only the
/// earliest it may. On macOS, `NSBackgroundActivityScheduler`, and only while
/// the live streams are down: a Mac app with a window open is already
/// streaming. #11's `BGProcessingTask` stays the pruner's: maintenance with
/// no network, on a looser schedule.
@MainActor
final class BackgroundRefresh {

    nonisolated static let taskIdentifier = "ca.pickysysadmin.Pondping.refresh"
    static let interval: TimeInterval = 30 * 60
    /// How long a refresh waits for the relay, out of iOS's 30 s or so (#102).
    static let relayLimit: Duration = .seconds(10)
    /// How long it waits for each outbox (#103, X-53a82563c9), and the
    /// longest one clear or delete may take meanwhile.
    static let outboxLimit: Duration = .seconds(3)

    /// Whether the system ends a refresh after about 30 s. The Mac's
    /// scheduler doesn't, so servers keep their full deadlines there.
    static var isTimeLimited: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    /// One part of a refresh, and what happens to it when time runs out.
    struct Step {
        /// Which part this is, so a test can check the app's own list and
        /// its order (#108).
        enum Name: Equatable {
            case catchUp, readSync, deleteSync, prune, relay, attachments
        }

        let name: Name?
        /// False for a step the next one may start without.
        let isAwaited: Bool
        fileprivate let run: @MainActor () async -> Void

        /// Ends by itself soon after it's cancelled, so it's awaited to the
        /// end and leaves nothing running.
        static func stopping(_ name: Name? = nil, _ work: @escaping @MainActor () async -> Void) -> Step {
            Step(name: name, isAwaited: true, run: work)
        }

        /// Shared with the app in front, or waiting on something that ignores
        /// cancellation. It isn't waited for once time is up, and whatever it
        /// hadn't sent stays queued for next time.
        ///
        /// With `limit`, the next step starts after that long even so, and
        /// the work carries on beside it.
        static func leaving(
            _ name: Name? = nil, atMost limit: Duration? = nil, _ work: @escaping @MainActor () async -> Void
        ) -> Step {
            Step(name: name, isAwaited: false) {
                await waitUnlessCancelled(for: Task { await work() }, atMost: limit)
            }
        }
    }

    let steps: [Step]
    private let serverTime: ServerTime?
    private let isTimeLimited: Bool
    private let now: () -> Date
    private let didEnd: @MainActor () -> Void
    #if os(macOS)
    private var activity: NSBackgroundActivityScheduler?
    #endif

    /// - Parameter serverTime: told while a refresh runs that time is short,
    ///   so no server can use up what the later steps need (#103).
    /// - Parameter didEnd: called however a refresh ends, cancelled or not.
    ///   iOS may suspend the app from then on (#123).
    init(
        now: @escaping () -> Date = Date.init,
        serverTime: ServerTime? = nil,
        isTimeLimited: Bool = BackgroundRefresh.isTimeLimited,
        didEnd: @escaping @MainActor () -> Void = {},
        steps: [Step]
    ) {
        self.didEnd = didEnd
        self.now = now
        self.serverTime = serverTime
        self.isTimeLimited = isTimeLimited
        self.steps = steps
    }

    /// The task's handler: one catch-up.
    ///
    /// Returns soon after it's cancelled, which is how SwiftUI says iOS's
    /// time is up (about 30 s). iOS counts the task as finished only when
    /// this returns, and may end the app if it doesn't (#89). No step starts
    /// after that.
    func run() async {
        serverTime?.isShort = isTimeLimited
        defer {
            serverTime?.isShort = false
            didEnd()
        }
        for step in steps {
            if Task.isCancelled { return }
            await step.run()
        }
    }

    /// Asks iOS for the next refresh. Called as the app leaves the front and
    /// at the start of each refresh, since a request runs at most once. At
    /// the start, so a refresh that iOS cuts short can't end the chain (#89).
    func schedule() {
        #if os(iOS)
        let earliest = now().addingTimeInterval(Self.interval)
        Task {
            let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
            request.earliestBeginDate = earliest
            // Fails in the simulator and when Background App Refresh is off,
            // as the pruner's does. The next launch catches up either way.
            try? await BGTaskScheduler.shared.submitTaskRequest(request)
        }
        #endif
    }

    #if os(macOS)
    /// The Mac's equivalent, started once at launch. `isLive` is read when it
    /// fires, so a window that's open skips the poll.
    func startMacScheduler(isLive: @escaping @MainActor () -> Bool) {
        guard activity == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.taskIdentifier)
        scheduler.repeats = true
        scheduler.interval = Self.interval
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                if !isLive() { await self?.run() }
                completion(.finished)
            }
        }
        activity = scheduler
    }
    #endif
}
