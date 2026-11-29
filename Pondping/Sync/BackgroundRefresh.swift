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

    private let work: @MainActor () async -> Void
    private let now: () -> Date
    #if os(macOS)
    private var activity: NSBackgroundActivityScheduler?
    #endif

    init(now: @escaping () -> Date = Date.init, work: @escaping @MainActor () async -> Void) {
        self.now = now
        self.work = work
    }

    /// The task's handler: one catch-up.
    func run() async {
        await work()
    }

    /// Asks iOS for the next refresh. Called as the app leaves the front and
    /// at the end of each refresh, since a request runs at most once.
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
