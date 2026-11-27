//
//  RetentionPruner.swift
//  Pondping
//

import Foundation
import Observation
#if os(iOS)
import BackgroundTasks
#endif

/// Applies retention (#11): deletes old messages and their files, and files
/// that age out before their message. Adapted from Pondscroll's
/// `CachePruner`, which prunes at the end of each sync.
///
/// **When it runs.** At launch, whenever the app comes to the front, after
/// Settings closes with a changed rule, and in the background: a
/// `BGProcessingTask` on iOS and iPadOS, and `NSBackgroundActivityScheduler`
/// on the Mac, where `BGTaskScheduler` doesn't exist. The store applies the
/// rules with a `now` this class is given, so tests move the clock.
///
/// **Throttled to once an hour**, except after a rule changes. Retention is
/// measured in days, so pruning on every glance at the app would only add
/// writes, and the store's `fetchCount` per subscription isn't free on a big
/// store.
///
/// The store never touches files. Every `RemovalResult` goes to
/// `didRemove`, which is `AttachmentDownloader.removeFiles`, as for sync's
/// deletes (#10).
@MainActor
@Observable
final class RetentionPruner {

    /// The identifier in `BGTaskSchedulerPermittedIdentifiers`
    /// (`Pondping-Info.plist`).
    nonisolated static let backgroundTaskIdentifier = "ca.pickysysadmin.Pondping.prune"

    /// How often the foreground prune does any work.
    nonisolated static let minimumInterval: TimeInterval = 60 * 60

    private let messages: any MessageStore
    private let rules: @MainActor () -> RetentionRules
    private let now: @MainActor () -> Date
    private let didRemove: @MainActor (RemovalResult) -> Void
    private let didChangeStore: @MainActor () async -> Void

    /// When a prune last finished, or nil if none has this launch or a rule
    /// has changed since.
    private(set) var lastPrunedAt: Date?
    private var running: Task<RemovalResult, Never>?

    #if os(macOS)
    private var activity: NSBackgroundActivityScheduler?
    #endif

    init(
        messages: any MessageStore,
        rules: @escaping @MainActor () -> RetentionRules,
        now: @escaping @MainActor () -> Date = { .now },
        didRemove: @escaping @MainActor (RemovalResult) -> Void,
        didChangeStore: @escaping @MainActor () async -> Void = {}
    ) {
        self.messages = messages
        self.rules = rules
        self.now = now
        self.didRemove = didRemove
        self.didChangeStore = didChangeStore
    }

    // MARK: - Pruning

    /// Prunes if the last prune was over an hour ago, or a rule has changed.
    @discardableResult
    func pruneIfDue() async -> RemovalResult {
        if let lastPrunedAt, now().timeIntervalSince(lastPrunedAt) < Self.minimumInterval {
            return RemovalResult()
        }
        return await prune()
    }

    /// Prunes now. A call while one is running waits for it instead of
    /// starting a second, since launch and the first `.active` arrive
    /// together.
    @discardableResult
    func prune() async -> RemovalResult {
        if let running { return await running.value }
        let rules = rules()
        let now = now()
        let task = Task { [messages] in
            (try? await messages.prune(rules, now: now)) ?? RemovalResult()
        }
        running = task
        let result = await task.value
        running = nil
        lastPrunedAt = now
        await finish(result)
        return result
    }

    /// A retention setting or a topic's override changed. Nothing is deleted
    /// here: the next `pruneIfDue` runs regardless of the hour.
    func rulesDidChange() {
        lastPrunedAt = nil
    }

    /// Settings' "Delete All Read Now": every read message, whatever its age.
    @discardableResult
    func deleteAllRead() async -> RemovalResult {
        let result = (try? await messages.deleteAllRead()) ?? RemovalResult()
        await finish(result)
        return result
    }

    private func finish(_ result: RemovalResult) async {
        didRemove(result)
        if result.messageCount > 0 || !result.attachmentLocalPaths.isEmpty {
            await didChangeStore()
        }
    }

    // MARK: - Background

    /// Asks the system for a background prune about a day from now. iOS
    /// decides when it actually runs, usually overnight on power. Called
    /// when the app goes to the background; submitting again replaces the
    /// earlier request.
    func scheduleBackgroundPrune() {
        #if os(iOS)
        let earliest = now().addingTimeInterval(24 * 60 * 60)
        Task {
            let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
            request.earliestBeginDate = earliest
            request.requiresNetworkConnectivity = false
            request.requiresExternalPower = false
            // Fails in the simulator and when Background App Refresh is off.
            // Neither is worth surfacing: the foreground prune covers both.
            try? await BGTaskScheduler.shared.submitTaskRequest(request)
        }
        #endif
    }

    #if os(macOS)
    /// The Mac's background prune: hourly, while the app is running, at a
    /// time the system picks. A Mac app often runs for days without coming
    /// to the front, so `.active` alone wouldn't prune it.
    func startMacScheduler() {
        guard activity == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.backgroundTaskIdentifier)
        scheduler.repeats = true
        scheduler.interval = Self.minimumInterval
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.pruneIfDue()
                completion(.finished)
            }
        }
        activity = scheduler
    }
    #endif
}
