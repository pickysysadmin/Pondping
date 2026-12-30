//
//  SyncEngine.swift
//  Pondping
//

import Foundation
import Observation

/// Keeps the local store up to date with every subscribed topic (#6), the way
/// Pondscroll's `SyncEngine` and `AppEnvironment.refresh` do for FreshRSS.
///
/// Two mechanisms, both writing through `MessageStore`:
///
/// - **Catch-up.** One poll per subscription, `since=<last id>` (or `all` for
///   a topic that has never synced), upserted with `advancesSyncMarker: true`,
///   and repeated while the answer is cut short (#100).
///   It runs when a server's live stream connects, again after a drop (#112), and on
///   pull-to-refresh (`refresh()`).
/// - **Live.** While the app is active, one `NtfySubscription` per server on a
///   multi-topic URL (`/a,b,c/json`), as #6 asks. One connection per server
///   rather than per topic, because iOS limits connections per host and a
///   server with a dozen topics would queue most of them.
///
/// **The stream opens before the catch-up runs.** The stream starts at
/// `since=none` and the catch-up runs after its `open` event, so a message
/// published between the two lands in one or both. Upsert dedupes, so both is
/// harmless. The other order would leave a window where a message is in
/// neither.
///
/// **Live messages move the `since=` marker only once the topic has caught
/// up** (#100, `topicsBehind`). The marker says everything before it was
/// fetched. A live message stored after a failed or cut catch-up used to move
/// it past what was missed, and nothing fetched that again.
///
/// Nothing here reads a `ModelContext` or the Keychain directly: the stores,
/// the credential store and the API are injected, so the tests drive a
/// scripted server against an in-memory store.
@MainActor
@Observable
final class SyncEngine {

    /// What the sidebar shows next to a server.
    nonisolated enum ServerState: Sendable, Equatable {
        /// No stream: the app is in the background, or the server has no
        /// topics.
        case idle
        case connecting
        case live
        /// The stream dropped. `NtfySubscription` is retrying on its own.
        case reconnecting(SyncProblem)
        /// Retrying can't help, or a refresh failed while not live.
        case failed(SyncProblem)

        var problem: SyncProblem? {
            switch self {
            case .reconnecting(let problem), .failed(let problem): problem
            case .idle, .connecting, .live: nil
            }
        }
    }

    private(set) var serverStates: [UUID: ServerState] = [:]
    /// Topics the server refused with a 403. They're left out of the stream,
    /// so one topic the account can't read doesn't fail the whole multi-topic
    /// connection, and retried on the next refresh. A topic whose catch-up
    /// got a 400 even at `since=all` (#58) is flagged here too, but stays in
    /// the stream, which doesn't send a marker.
    private(set) var topicProblems: [UUID: SyncProblem] = [:]
    /// Topics whose stream is open but whose backlog hasn't been fetched to
    /// the end since. Their live messages are stored without moving the marker,
    /// so the next catch-up still starts before the gap (#100, F-92e9f27c9e).
    ///
    /// The number tells one gap from the next. A poll closes only the gap that
    /// was open when it started: one sent before the stream connected may have
    /// missed a message published in between.
    @ObservationIgnored private var topicsBehind: [UUID: Int] = [:]
    @ObservationIgnored private var lastGap = 0
    /// How long each server's latest catch-up in the foreground took, for the
    /// servers where that was slow (#111). Settings shows it.
    ///
    /// Not saved: the next launch catches up anyway, and measures again.
    private(set) var slowCatchUps: [UUID: Duration] = [:]
    private(set) var isRefreshing = false
    /// True between `startLive()` and `stopLive()`.
    private(set) var isLive = false

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    private let credentials: any NtfyCredentialStoring
    private let makeAPI: NtfyAPIFactory
    /// Called after a write, so the sidebar can reload (#5's `load()`).
    private let didChangeStore: @MainActor () async -> Void
    /// Handed what a `message_delete` removed, so its attachment files go
    /// too (#10).
    private let didRemove: @MainActor (RemovalResult) -> Void
    /// The cap applied after each write (#52). A parameter so tests can use
    /// a small one.
    private let messagesPerTopic: Int
    /// The longest one server's catch-up may take in a refresh (#81) or
    /// after a subscribe (#91). A parameter so tests can use a short one.
    private let serverDeadline: Duration

    /// `serverDeadline` while iOS's background time is running (#103).
    private let shortDeadline: Duration
    private let serverTime: ServerTime
    /// Every poll runs in its server's lane (#114), so removing the server or
    /// the topic ends it.
    private let lanes: ServerLanes
    /// Topics whose server left messages out of a catch-up (#109).
    private let missedMessages: MissedMessages
    @ObservationIgnored private let clock = ContinuousClock()

    private var streamTasks: [UUID: Task<Void, Never>] = [:]
    /// The topics each server's stream was last opened with: all but those
    /// refused then (#127).
    @ObservationIgnored private var openedTopics: [UUID: Set<UUID>] = [:]
    /// Which topics' queued clears and deletes may go out (#123).
    @ObservationIgnored private var gate = OutboxGate()
    /// Each server's topics whose stream is connected and being read, once the
    /// catch-up after its `open` is over. During that catch-up what the stream
    /// brings waits unread, so it doesn't count yet.
    @ObservationIgnored private var streamedTopics: [UUID: Set<UUID>] = [:]
    /// Called when a topic's queued rows may go, to send them. Set after
    /// `init`, because the outboxes it calls ask this engine `holdsOutbox`.
    @ObservationIgnored var didCatchUp: @MainActor () -> Void = {}
    /// How long a catch-up counts when no stream follows it (#123): in a
    /// background refresh, or while the stream can't connect.
    static let unstreamedLease: Duration = .seconds(30)
    /// Topics whose latest catch-up stopped at `maxPollsPerCatchUp`. Left out
    /// of the retries below: each could fetch another 64 MiB.
    @ObservationIgnored private var unfinishedBacklogs: Set<UUID> = []
    /// Polls again for topics whose poll failed while their stream is up
    /// (#123). Nothing else would until the stream dropped, days later on a
    /// Mac, and their queued rows would wait as long.
    @ObservationIgnored private var catchUpRetries: [UUID: Task<Void, Never>] = [:]
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The time, for `unstreamedLease`. A clock that runs on while the app is
    /// suspended, so a lease never outlasts that.
    private let instant: @MainActor () -> ContinuousClock.Instant
    /// The device's time asleep since this was made. A Mac can sleep with its
    /// streams open, and nothing says they missed anything until they time
    /// out, up to 90 s after it wakes (#123).
    private let timeAsleep: @MainActor () -> Duration
    @ObservationIgnored private var noticedTimeAsleep: Duration
    /// The refresh under way. It clears this itself, as its last step.
    private var refreshTask: Task<Void, Never>?
    /// Whether anything but background refresh asked for `refreshTask`, so
    /// iOS ending the background task mustn't stop it (#89).
    private var isRefreshWantedInFront = false
    /// Set when the refresh under way has stopped polling and left servers
    /// out for lack of background time, so a reader mustn't join it (#103).
    @ObservationIgnored private var hasUnfinishedServers = false

    init(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        didChangeStore: @escaping @MainActor () async -> Void = {},
        didRemove: @escaping @MainActor (RemovalResult) -> Void = { _ in },
        messagesPerTopic: Int = RetentionRules.defaultMessagesPerTopic,
        serverDeadline: Duration = SyncEngine.serverDeadline,
        serverTime: ServerTime = ServerTime(),
        missedMessages: MissedMessages = MissedMessages(),
        shortDeadline: Duration = SyncEngine.shortDeadline,
        lanes: ServerLanes = ServerLanes(),
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        instant: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        timeAsleep: @escaping @MainActor () -> Duration = SyncEngine.sleepMeter()
    ) {
        self.instant = instant
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.timeAsleep = timeAsleep
        self.noticedTimeAsleep = timeAsleep()
        self.lanes = lanes
        self.serverTime = serverTime
        self.missedMessages = missedMessages
        self.shortDeadline = shortDeadline
        self.subscriptions = subscriptions
        self.messages = messages
        self.credentials = credentials
        self.makeAPI = makeAPI
        self.didChangeStore = didChangeStore
        self.didRemove = didRemove
        self.messagesPerTopic = messagesPerTopic
        self.serverDeadline = serverDeadline
    }

    /// Two minutes: two full-length requests (`NtfyClient.requestDeadline`),
    /// or a great many topics that answer at once. A server that runs out
    /// keeps what its finished topics brought, and the rest wait for the
    /// next refresh.
    static let serverDeadline: Duration = .seconds(120)

    /// What catch-up may take of iOS's 30 s or so of background time (#103,
    /// F-a865219ce5). Servers are polled side by side, so this is for all of
    /// them together. One cut off here keeps the batches it stored.
    static let shortDeadline: Duration = .seconds(8)

    func state(for serverID: UUID) -> ServerState {
        serverStates[serverID] ?? .idle
    }

    // MARK: - Catch-up

    /// Polls every subscription, and reopens any stream that had given up.
    /// A call while one is already running waits for that one instead of
    /// polling twice, as pull-to-refresh and a foreground can land together.
    ///
    /// Cancelling the caller doesn't stop it, on purpose: SwiftUI cancels a
    /// `.refreshable` action when its view goes away, and a reader who pulls
    /// and then opens another topic still wants the messages. Background
    /// refresh is the one caller that has to stop (`refreshUntilCancelled`).
    func refresh() async {
        await startOrJoinRefresh(inFront: true).value
    }

    /// `refresh()` for background refresh, which has to be done when iOS says
    /// its time is up (#89). SwiftUI says so by cancelling the task, and iOS
    /// may end an app whose handler doesn't return.
    ///
    /// Once cancelled, this stops the refresh and returns when a store write
    /// already under way has finished, so the app isn't suspended in the
    /// middle of one. If the reader asked for the same refresh, it carries
    /// on for them and this returns at once.
    func refreshUntilCancelled() async {
        guard !Task.isCancelled else { return }
        let task = await startOrJoinRefresh(inFront: false)
        // The reader's own refresh keeps its long deadlines, so background
        // refresh moves on without it (#103).
        let limit = serverTime.isShort && isRefreshWantedInFront ? shortDeadline : nil
        await waitUnlessCancelled(for: task, atMost: limit)
        guard Task.isCancelled, refreshTask == task, !isRefreshWantedInFront else { return }
        task.cancel()
        await task.value
    }

    private func startOrJoinRefresh(inFront: Bool) async -> Task<Void, Never> {
        // One that was cancelled is only finishing its last write. Joining it
        // would tell a reader who just opened the app that it had refreshed.
        // The same goes for one that has left servers out (#103).
        while let refreshTask, refreshTask.isCancelled || (inFront && hasUnfinishedServers) {
            await refreshTask.value
        }
        if let refreshTask {
            if inFront { isRefreshWantedInFront = true }
            return refreshTask
        }
        isRefreshWantedInFront = inFront
        hasUnfinishedServers = false
        let task = Task {
            await performRefresh()
            refreshTask = nil
        }
        refreshTask = task
        return task
    }

    private func performRefresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        // Side by side (#114), each in its server's lane, so a server that
        // trickles its answer (#81, F-a865219ce5) delays nobody else. They
        // took turns while a poll could hold 16 MB (#48); now
        // `NtfyClient.pollWork` limits what they hold together.
        var unfinished: Set<UUID>?
        while true {
            guard let (servers, topics) = await loadSubscriptions() else { return }
            let isShort = serverTime.isShort && !isRefreshWantedInFront
            var left: Set<UUID> = []
            await withTaskGroup(of: (UUID, Bool).self) { group in
                for server in servers where unfinished?.contains(server.id) ?? true {
                    let own = topics.filter { $0.serverID == server.id }
                    guard !own.isEmpty else { continue }
                    group.addTask { (server.id, await self.refresh(server, own, isShort: isShort)) }
                }
                for await (id, isDone) in group where !isDone { left.insert(id) }
            }
            // Out of background time (#89). No reload either: it can send to
            // the relay and start a download sweep, and coming to the front
            // reloads the panes anyway.
            if Task.isCancelled { return }
            unfinished = left
            // The reader joined after the short deadline cut some servers off.
            // They're owed the full one.
            guard isRefreshWantedInFront, !left.isEmpty else { break }
        }
        hasUnfinishedServers = unfinished?.isEmpty == false
        await didChangeStore()

        // A pull-to-refresh is how the reader says "try again", so a stream
        // that had given up gets another go, and so does one whose topics
        // aren't the ones to stream any more: a poll that got through clears a
        // topic's 403, but the open stream still leaves it out, so it looked
        // healthy and got nothing live (#127, X-e53574e9e9). Only a refresh
        // does this, so a server that alternates 403 and 200 costs a reopen a
        // refresh, not a loop. From a fresh read (#103,
        // F-e10a5ff42f): a server removed during the polls above has no stream
        // either, and used to get a new one from the old list. This also
        // forgets the state such a server was given above.
        guard let (current, topics) = await loadSubscriptions(), isLive else { return }
        for server in current {
            let own = topics.filter { $0.serverID == server.id }
            guard streamTasks[server.id] == nil || state(for: server.id).isFailed
                    || openedTopics[server.id] != Set(streamable(own).map(\.id))
            else { continue }
            openStream(server, own)
        }
    }

    /// One server's part of a refresh. False if it was cut short.
    private func refresh(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot], isShort: Bool) async -> Bool {
        // Read before the poll (#111): one that began in the background
        // isn't the reader's, even if they join part way.
        let isInFront = isRefreshWantedInFront
        let started = clock.now
        let outcome = await catchUpWithinDeadline(server, topics, limit: isShort ? shortDeadline : serverDeadline, isShort: isShort)
        // Removed meanwhile, so there's nothing to say about it.
        if Task.isCancelled || lanes.isClosed(server.id) { return true }
        if isInFront { noteCatchUp(of: server.id, took: clock.now - started) }
        switch outcome {
        case .finished:
            if case .failed = state(for: server.id), !isLive {
                serverStates[server.id] = .idle
            }
        case .failed(let problem):
            // A live stream reports its own state; a failed poll mustn't
            // paint a working stream red.
            if state(for: server.id) != .live {
                serverStates[server.id] = .failed(problem)
            }
        case .cutShort:
            return false
        }
        // Shown now, not when the slowest server is done. Not from the
        // background, where it can start a download sweep before its step.
        if isInFront { Task { await didChangeStore() } }
        return true
    }

    /// Records a whole foreground catch-up's time, or that it was quick
    /// (#111). However it ended, as in `ServerTime` (#103): a live server
    /// whose polls run out of time shows no problem anywhere else.
    ///
    /// Not for a subscribe's catch-up, which polls only the new topics. The
    /// stream it reopens catches up on all of them.
    func noteCatchUp(of serverID: UUID, took time: Duration) {
        let slow = ServerTime.isSlow(time, of: serverDeadline) ? time : nil
        // Only a change, so Settings isn't redrawn by every refresh.
        if slowCatchUps[serverID] != slow { slowCatchUps[serverID] = slow }
    }

    private enum CatchUpOutcome {
        case finished
        case failed(SyncProblem)
        /// The refresh was cancelled, or background refresh's short deadline
        /// passed. Neither says anything is wrong with the server.
        case cutShort
    }

    /// `catchUp`, cut off at `limit` (#81). A server that runs out is
    /// unreachable as far as the sidebar is concerned, unless the limit was
    /// background refresh's short one.
    ///
    /// Each topic that's done is released at once, so one cut off here keeps
    /// only its own rows waiting, and the rest don't wait for the slowest. A
    /// stream's own catch-up passes `settled` and releases them itself, later.
    private func catchUpWithinDeadline(
        _ server: ServerSnapshot, _ topics: [SubscriptionSnapshot], limit: Duration, isShort: Bool,
        settled: (@MainActor @Sendable (SettledTopic) -> Void)? = nil
    ) async -> CatchUpOutcome {
        do {
            let problem = try await withDeadline(limit) {
                await self.catchUp(server, topics) { topic in
                    if let settled { settled(topic) } else { self.release([topic], on: server.id) }
                }
            }
            return Task.isCancelled ? .cutShort : problem.map(CatchUpOutcome.failed) ?? .finished
        } catch {
            return Task.isCancelled || isShort ? .cutShort : .failed(SyncProblem(error))
        }
    }

    /// Polls one server's subscriptions in turn. Returns the problem that
    /// stopped it, if any. A 403 or a 400 is a problem with one topic,
    /// recorded in `topicProblems`, and the rest carry on (#58). Anything
    /// else (a 401, an unreachable server) would fail every topic the same
    /// way, so it stops.
    ///
    /// `settled` is told about each topic whose queued rows needn't wait any
    /// longer (#123): one fetched to the end, or one that never can be. Not
    /// one waiting for the reader to accept the server's terms (#145): it can
    /// be fetched after that, and the server takes no clear or delete before.
    private func catchUp(
        _ server: ServerSnapshot, _ topics: [SubscriptionSnapshot], settled: @MainActor (SettledTopic) -> Void
    ) async -> SyncProblem? {
        guard let api = api(for: server) else {
            // Never contacted (#121), so the outboxes only drop its rows.
            for topic in topics { settled(refusal(of: topic.id)) }
            return Self.unusableAddress
        }
        for subscription in topics {
            noticeSleep()
            let ticket = gate.ticket
            do {
                let isCaughtUp = try await lanes.run(server.id, topic: subscription.id) {
                    try await self.catchUp(subscription, api)
                }
                topicProblems[subscription.id] = nil
                if isCaughtUp {
                    unfinishedBacklogs.remove(subscription.id)
                    settled(SettledTopic(id: subscription.id, ticket: ticket, isRefused: false))
                } else {
                    unfinishedBacklogs.insert(subscription.id)
                }
            } catch {
                // Unsubscribed since `topics` was read (#103), or while it was
                // polled. Neither is the server's problem.
                if lanes.isClosed(server.id) { return nil }
                if lanes.isClosed(server.id, topic: subscription.id) { continue }
                if error is CancellationError { return nil }
                unfinishedBacklogs.remove(subscription.id)
                let problem = SyncProblem(error)
                if problem.isTopicRefusal || error as? NtfyError == .httpFailure(status: 400) {
                    topicProblems[subscription.id] = problem
                    if problem != .termsNotAccepted { settled(refusal(of: subscription.id)) }
                    continue
                }
                if problem == .unauthorized {
                    for topic in topics { settled(refusal(of: topic.id)) }
                }
                return problem
            }
        }
        return nil
    }

    /// Catches up one topic: polls from its stored marker, and again from the
    /// last event for as long as the answer is cut short (#100).
    ///
    /// At most `maxPollsPerCatchUp` times, because a server can cut every
    /// answer and never run out. A topic still not at the end by then stays in
    /// `topicsBehind`, and the next catch-up carries on from the marker. That
    /// isn't shown as a problem: the server is answering, and the topic gets
    /// further each time. False for that one.
    private func catchUp(_ subscription: SubscriptionSnapshot, _ api: any NtfyAPI) async throws -> Bool {
        let gap = topicsBehind[subscription.id]
        var since = try await messages.lastMessageID(for: subscription.id).map(NtfySince.id) ?? .all
        for _ in 0..<Self.maxPollsPerCatchUp {
            let progress = PollProgress()
            // Stored as it arrives (#114), oldest first, so the marker never
            // passes anything still to come. A poll that fails half way keeps
            // what it brought, and the next one carries on from there.
            let end = try await pollOrWholeCache(subscription, since: since, api) { batch in
                try await self.store(batch, of: subscription, progress)
            }
            guard end.isTruncated else {
                if topicsBehind[subscription.id] == gap { topicsBehind[subscription.id] = nil }
                return true
            }
            // Nothing to carry on from (one endless line), or no further than
            // last time. Asking again would get the same answer.
            guard let last = progress.last, since != .id(last.id) else { return false }
            try await messages.resumeSync(after: last, subscriptionID: subscription.id)
            since = .id(last.id)
        }
        return false
    }

    /// How far one poll has got.
    private final class PollProgress {
        var isFirstBatch = true
        /// The newest event a later poll can start from.
        var last: NtfyMessage?
    }

    /// Stores one batch of a catch-up poll.
    private func store(_ batch: NtfyPollBatch, of subscription: SubscriptionSnapshot, _ progress: PollProgress) async throws {
        // One that arrives after the cancel isn't stored (#89). `apply` checks
        // again between chunks.
        try Task.checkCancellation()
        // Before the messages are stored: that moves the marker, and the
        // next poll won't say it again. The marker isn't held back, since
        // the topic would only fetch the same 10 MB every time (#109). The
        // first batch has the oldest message kept, which decides it.
        if progress.isFirstBatch, Self.missedMessages(in: batch, of: subscription) { missedMessages.note(subscription.id) }
        progress.isFirstBatch = false
        try await apply(batch.messages, to: subscription.id, advancesSyncMarker: true)
        if let last = batch.messages.last(where: Message.hasStorableIDs) { progress.last = last }
    }

    /// Whether the messages the server left out of a poll are ones the reader
    /// was following (#109), by its first batch.
    ///
    /// What's left out is older than the first message kept. If that one is
    /// from before the subscription, so is everything left out, and a new
    /// subscription to a busy topic hasn't missed anything. "Has no marker yet"
    /// isn't the test: a quiet topic that never had a message is the one where
    /// a flood hides the first alert. Likewise, `since=all` after a refused
    /// marker (#58) leaves out only messages from before the marker's time if
    /// it reaches back that far.
    ///
    /// With nothing readable to compare, it says so: a needless notice costs
    /// less than a missed alert.
    private static func missedMessages(in batch: NtfyPollBatch, of subscription: SubscriptionSnapshot) -> Bool {
        guard batch.droppedOldest else { return false }
        guard let oldestKept = batch.messages.first?.time else { return true }
        return oldestKept >= subscription.newestMessageTime ?? subscription.createdAt
    }

    /// 64 MiB at `NtfyClient.pollBodyLimit`, never in memory whole (#114).
    static let maxPollsPerCatchUp = 4

    /// Notes that a topic may be missing messages from before now.
    private func markBehind(_ subscriptionID: UUID) {
        lastGap += 1
        topicsBehind[subscriptionID] = lastGap
        gate.close([subscriptionID])
    }

    /// Polls a topic from `since`, and falls back to `since=all` when the
    /// server refuses the marker (#58).
    ///
    /// ntfy answers a well-formed id it doesn't know with its whole cache,
    /// but a malformed one with `400 invalid since parameter` (checked on
    /// 2.38.3). A real ntfy only hands out valid ids, so this takes a server
    /// with another id format or a corrupted marker. Without the fallback,
    /// every catch-up for the topic failed the same way while its stream
    /// stayed green, and missed messages were never fetched. Upsert skips
    /// what's already stored, so the whole cache costs a bigger response
    /// and nothing else.
    ///
    /// The marker isn't reset. It moves forward in time only, so it keeps the
    /// refused id until a newer message arrives, and until then each catch-up
    /// for the topic polls twice. Resetting it would take a new store call
    /// for a case no real server is known to produce.
    private func pollOrWholeCache(
        _ subscription: SubscriptionSnapshot,
        since: NtfySince,
        _ api: any NtfyAPI,
        receive: @escaping NtfyPollReceiver
    ) async throws -> NtfyPollEnd {
        do {
            return try await api.poll(topics: [subscription.topic], since: since, receive: receive)
        } catch NtfyError.httpFailure(status: 400) where since != .all {
            return try await api.poll(topics: [subscription.topic], since: .all, receive: receive)
        }
    }

    /// Catches up topics that were just subscribed to: the server's cache
    /// for each in turn, then one fresh stream for the server, so they join
    /// the live connection together (#79).
    ///
    /// They must all be on **one server**, `serverID`: a subscribe and an
    /// import both work on one.
    ///
    /// Doesn't wait for any of it: only the tests wait for the returned task.
    /// The Subscribe sheet used to stay up for the catch-up, a minute a topic
    /// on a server that trickles its answers (#91). The catch-up gets the same
    /// deadline as in a refresh (#81), so the stream always reconnects.
    @discardableResult
    func didSubscribe(_ added: [SubscriptionSnapshot], serverID: UUID) -> Task<Void, Never> {
        // Shows the topics before their messages. On its own, because the
        // app's reload ends with the relay registration, and neither the
        // sheet nor the catch-up should wait for a slow relay.
        Task { await didChangeStore() }
        return Task {
            guard let server = try? await subscriptions.server(id: serverID) else { return }
            let outcome = await catchUpWithinDeadline(server, added, limit: serverDeadline, isShort: false)
            if case .failed(let problem) = outcome, state(for: serverID) != .live {
                serverStates[serverID] = .failed(problem)
            }
            await didChangeStore()
            // Also forgets the state set above if the server was removed
            // while this ran.
            await reconnect(serverID: serverID)
        }
    }

    // MARK: - Live

    /// Opens a stream per server. Called when the scene becomes active.
    func startLive() async {
        // Launch runs this from the root view's task and from the first
        // `.active`, which can both happen. One set of streams is enough.
        guard !isLive else { return }
        isLive = true
        await openStreams()
    }

    private func openStreams() async {
        // Live again after the read: `stopLive()` can run during it, and a
        // stream opened then would stay open behind the app's back.
        guard let (servers, all) = await loadSubscriptions(), isLive else { return }
        for server in servers {
            openStream(server, all.filter { $0.serverID == server.id })
        }
    }

    /// Closes every stream. Called when the scene goes to the background,
    /// where iOS would suspend the socket anyway. Background refresh is #13.
    func stopLive() {
        isLive = false
        for task in streamTasks.values { task.cancel() }
        streamTasks = [:]
        for id in Array(catchUpRetries.keys) { stopRetrying(id) }
        // Nothing is listening from here on, so nothing goes out until a
        // catch-up has run (#123, X-c5390f6139). The undo and retry timers
        // go on, and fire at once when iOS resumes the app.
        closeOutboxes()
        for id in serverStates.keys where !(serverStates[id]?.isFailed ?? false) {
            serverStates[id] = .idle
        }
    }

    /// Reopens one server's stream with its current topics, after a
    /// subscribe, an unsubscribe or a change of credentials. A no-op while
    /// not live, beyond forgetting a removed server.
    func reconnect(serverID: UUID) async {
        streamTasks.removeValue(forKey: serverID)?.cancel()
        stopRetrying(serverID)
        stopListening(serverID)
        guard let server = try? await subscriptions.server(id: serverID) else {
            openedTopics[serverID] = nil
            serverStates[serverID] = nil
            slowCatchUps[serverID] = nil
            return
        }
        let all = (try? await subscriptions.subscriptions()) ?? []
        // Forget flags on topics that have been unsubscribed.
        let remaining = Set(all.map(\.id))
        for id in topicProblems.keys where !remaining.contains(id) {
            topicProblems[id] = nil
        }
        for id in topicsBehind.keys where !remaining.contains(id) {
            topicsBehind[id] = nil
        }
        unfinishedBacklogs.formIntersection(remaining)
        let topics = all.filter { $0.serverID == serverID }
        guard isLive else { return }
        openStream(server, topics)
    }

    private func openStream(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot]) {
        streamTasks.removeValue(forKey: server.id)?.cancel()
        stopRetrying(server.id)
        stopListening(server.id)
        gate.close(topics.map(\.id))
        // Refused earlier, and only a refresh asks again, so nothing below
        // would ever let these go.
        release(topics.filter { topicProblems[$0.id] == .forbidden }.map { refusal(of: $0.id) }, on: server.id)
        let streamed = streamable(topics)
        openedTopics[server.id] = Set(streamed.map(\.id))
        let api = streamed.isEmpty ? nil : api(for: server)
        guard let api else {
            // Said, not left looking idle: nothing would ever arrive (#121).
            serverStates[server.id] = streamed.isEmpty ? .idle : .failed(Self.unusableAddress)
            // Nothing left to catch up, so nothing would replace it (#111).
            slowCatchUps[server.id] = nil
            // Its address can't be used, so its rows are only dropped.
            release(streamed.map { refusal(of: $0.id) }, on: server.id)
            return
        }
        serverStates[server.id] = .connecting
        // Opened here rather than inside the task, so the connection exists
        // as soon as this returns and the tests can drive it at once.
        let events = api.events(topics: streamed.map(\.topic).sorted())
        streamTasks[server.id] = Task { [weak self] in
            await self?.runStream(server, streamed, api, events)
        }
    }

    /// The topics a stream is opened with: all but the refused ones.
    private func streamable(_ topics: [SubscriptionSnapshot]) -> [SubscriptionSnapshot] {
        topics.filter { topicProblems[$0.id]?.isTopicRefusal != true }
    }

    // MARK: - The outboxes' gate (#123)

    /// Whether a topic's queued read clears and server deletes wait for now.
    /// `didCatchUp` says when to ask again.
    func holdsOutbox(of subscriptionID: UUID) -> Bool {
        noticeSleep()
        return !gate.isOpen(subscriptionID, at: instant())
    }

    /// The background refresh is over. iOS may suspend the app at any moment,
    /// so what it caught up on doesn't count any more. A stream that opened
    /// meanwhile, because the reader came back, does.
    func backgroundRefreshDidEnd() {
        gate.closeExpiring()
    }

    /// What a catch-up settled, gathered to be released together.
    @MainActor
    private final class SettledTopics {
        var all: [SettledTopic] = []
    }

    /// A topic whose queued rows needn't wait for more of its messages.
    private struct SettledTopic {
        let id: UUID
        /// The gate's, from before its poll.
        let ticket: Int
        /// The server won't let the reader read it, so no catch-up will ever
        /// come (`docs/notes/60-sequence-order.md`).
        let isRefused: Bool
    }

    private func refusal(of subscriptionID: UUID) -> SettledTopic {
        SettledTopic(id: subscriptionID, ticket: gate.ticket, isRefused: true)
    }

    private func release(_ topics: [SettledTopic], on serverID: UUID) {
        noticeSleep()
        var isAnyOpen = false
        for topic in topics {
            let lasts = topic.isRefused ? isLive : streamedTopics[serverID]?.contains(topic.id) ?? false
            let expiry = lasts ? nil : instant() + Self.unstreamedLease
            let wasOpen = gate.isOpen(topic.id, at: instant())
            if gate.open(topic.id, since: topic.ticket, expiry: expiry), !wasOpen { isAnyOpen = true }
        }
        if isAnyOpen { didCatchUp() }
    }

    /// A server's stream has stopped bringing messages.
    private func stopListening(_ serverID: UUID) {
        gate.close(streamedTopics.removeValue(forKey: serverID) ?? [])
    }

    private func closeOutboxes() {
        streamedTopics = [:]
        gate.closeAll()
    }

    /// After a sleep, every stream may have missed something without having
    /// noticed. Opens them again, which catches up.
    private func noticeSleep() {
        let asleep = timeAsleep()
        // Two clocks read one after the other are never exactly equal.
        guard asleep - noticedTimeAsleep > .seconds(1) else { return }
        noticedTimeAsleep = asleep
        closeOutboxes()
        if isLive { Task { await openStreams() } }
    }

    nonisolated static func sleepMeter() -> @MainActor () -> Duration {
        let (all, awake) = (ContinuousClock.now, SuspendingClock.now)
        return { (ContinuousClock.now - all) - (SuspendingClock.now - awake) }
    }

    /// Keeps polling the topics whose poll failed while their stream is up,
    /// at the outboxes' own intervals, until none is left.
    private func retryCatchUp(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot]) {
        guard catchUpRetries[server.id] == nil, !retryDelays.isEmpty, !owed(topics).isEmpty else { return }
        catchUpRetries[server.id] = Task { [weak self, sleep, retryDelays] in
            var attempt = 0
            while true {
                try? await sleep(retryDelays[min(attempt, retryDelays.count - 1)])
                attempt += 1
                guard !Task.isCancelled, let self else { return }
                var owed = self.owed(topics)
                // From a different topic each time, so one that fills the
                // server's deadline can't keep the ones after it from ever
                // being polled (#127).
                if !owed.isEmpty {
                    let first = attempt % owed.count
                    owed = Array(owed[first...] + owed[..<first])
                }
                var outcome = CatchUpOutcome.finished
                if !owed.isEmpty {
                    outcome = await catchUpWithinDeadline(server, owed, limit: serverDeadline, isShort: false)
                    if Task.isCancelled { return }
                    await didChangeStore()
                }
                if Task.isCancelled { return }
                var isRefused = false
                if case .failed(.unauthorized) = outcome { isRefused = true }
                if isRefused || self.owed(topics).isEmpty {
                    catchUpRetries[server.id] = nil
                    return
                }
            }
        }
    }

    private func owed(_ topics: [SubscriptionSnapshot]) -> [SubscriptionSnapshot] {
        topics.filter {
            topicsBehind[$0.id] != nil && topicProblems[$0.id] == nil && !unfinishedBacklogs.contains($0.id)
        }
    }

    private func stopRetrying(_ serverID: UUID) {
        catchUpRetries.removeValue(forKey: serverID)?.cancel()
    }

    private func runStream(
        _ server: ServerSnapshot,
        _ topics: [SubscriptionSnapshot],
        _ api: any NtfyAPI,
        _ events: AsyncStream<NtfySubscription.Event>
    ) async {
        let byTopic = Dictionary(topics.map { ($0.topic, $0.id) }, uniquingKeysWith: { first, _ in first })
        // At first, and after every dropped connection.
        var mayHaveGap = true
        var isFirstConnection = true
        /// The gate's, from just after the last gap that put every topic behind.
        var ticketSinceGap = gate.ticket

        for await event in events {
            if Task.isCancelled { return }
            switch event {
            case .connected:
                serverStates[server.id] = .live
                // Every topic, after a drop too (#112). `NtfySubscription`
                // resumes from the last id it saw, but ntfy caps that replay
                // at the newest 10 MB and, unlike a poll, doesn't say what it
                // left out. The poll starts at the marker, which live messages
                // don't move until it's done.
                //
                // A reconnect with no drop before it (the stream's buffer
                // overflowed, #70) only polls topics still behind (#100): a
                // busy stream does that over and over. Not a refused topic on
                // any reconnect, which waits for a refresh.
                if mayHaveGap {
                    topics.forEach { markBehind($0.id) }
                    ticketSinceGap = gate.ticket
                }
                let behind = topics.filter {
                    topicsBehind[$0.id] != nil && (isFirstConnection || topicProblems[$0.id] == nil)
                }
                isFirstConnection = false
                mayHaveGap = false
                // Kept until the pass is over, unlike a refresh's (#123).
                let settled = SettledTopics()
                if !behind.isEmpty {
                    let started = clock.now
                    // With a server's deadline (#127, X-588bfb5c95): no event
                    // is taken until this returns, so one flooded topic held
                    // back every other topic's live messages for minutes. A
                    // topic cut off stays in `topicsBehind`, so its marker
                    // doesn't move, and `retryCatchUp` below takes it up.
                    _ = await catchUpWithinDeadline(server, behind, limit: serverDeadline, isShort: false) {
                        settled.all.append($0)
                    }
                    // Cancelled, a newer stream has its own catch-up to do.
                    if !Task.isCancelled {
                        // A few topics' time says nothing about the rest (#111).
                        if behind.count == topics.count {
                            noteCatchUp(of: server.id, took: clock.now - started)
                        }
                    }
                }
                if !Task.isCancelled {
                    // Only now, not as each topic is done: what the stream
                    // brought during the catch-up is still waiting to be read.
                    streamedTopics[server.id] = Set(topics.map(\.id))
                    // Also what a refresh fetched to the end meanwhile (#139,
                    // F-d71aabb7a5). It could only open those for
                    // `unstreamedLease`, and `owed` leaves them out, so if this
                    // pass didn't get to them they'd stay shut until the stream
                    // dropped. Not being behind is the test, not an open gate:
                    // the lease may have run out already, and the stream has
                    // been connected since before the poll. The ticket is from
                    // the gap, so a later one still wins.
                    let caughtUp = topics.filter { topicsBehind[$0.id] == nil }.map {
                        SettledTopic(id: $0.id, ticket: ticketSinceGap, isRefused: false)
                    }
                    // And the refused ones, which a reconnect doesn't poll.
                    release(
                        settled.all + caughtUp + topics.filter {
                            topicProblems[$0.id].map { $0 != .termsNotAccepted } ?? false
                        }.map { refusal(of: $0.id) },
                        on: server.id
                    )
                    retryCatchUp(server, topics)
                }
                if !behind.isEmpty { await didChangeStore() }
            case .message(let message):
                // A multi-topic stream says which topic each message is for.
                guard let subscriptionID = byTopic[message.topic] else { continue }
                do {
                    let mayHaveChanged = try await apply(
                        [message],
                        to: subscriptionID,
                        advancesSyncMarker: topicsBehind[subscriptionID] == nil
                    )
                    // Not awaited (#17): the next message is applied while the
                    // panes reload, and the app's `CoalescedReload` folds a
                    // burst's reloads into one or two instead of one apiece.
                    //
                    // Not for a clear that marked nothing (#136). A big Mark
                    // All as Read comes back as one for each message, and
                    // reloading for them kept an iPad at 40% CPU until the
                    // last had gone out.
                    if mayHaveChanged { Task { await didChangeStore() } }
                } catch {
                    // A store write failing is rare and not the server's
                    // fault. The next catch-up re-fetches the message, as long
                    // as the ones after it don't move the marker (#100).
                    markBehind(subscriptionID)
                    retryCatchUp(server, topics)
                }
            case .disconnected(let error, _):
                mayHaveGap = true
                // Before the reconnect, which can be a minute away (#123,
                // X-cea6776c8d).
                stopListening(server.id)
                stopRetrying(server.id)
                serverStates[server.id] = .reconnecting(SyncProblem(error))
            case .failed(let error):
                let problem = SyncProblem(error)
                stopListening(server.id)
                stopRetrying(server.id)
                if problem.isTopicRefusal {
                    await isolateForbiddenTopics(server, topics, api, problem)
                } else {
                    serverStates[server.id] = .failed(problem)
                    // It might take a delete all the same. Anything else, a
                    // 404 from a proxy say, may pass, so its rows wait.
                    if problem == .unauthorized { release(topics.map { refusal(of: $0.id) }, on: server.id) }
                }
                return
            }
        }
    }

    /// A 403 on a multi-topic stream doesn't say which topic was refused, so
    /// each is polled once to find out. The refused ones are flagged and the
    /// stream reopens without them.
    private func isolateForbiddenTopics(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot], _ api: any NtfyAPI, _ problem: SyncProblem) async {
        var refusedAny = false
        for subscription in topics {
            // Cancelled when the server or a topic is removed (#103).
            if Task.isCancelled { return }
            do {
                try await lanes.run(server.id, topic: subscription.id) {
                    try await api.checkAccess(topic: subscription.topic)
                }
            } catch where SyncProblem(error).isTopicRefusal {
                topicProblems[subscription.id] = SyncProblem(error)
                refusedAny = true
            } catch {
                // Not this topic's fault. Leave it in.
            }
        }
        guard !Task.isCancelled, isLive else { return }
        if refusedAny {
            openStream(server, topics)
        } else {
            // The stream was refused but no single topic is. Nothing to drop,
            // so stop rather than loop.
            serverStates[server.id] = .failed(problem)
            if problem != .termsNotAccepted { release(topics.map { refusal(of: $0.id) }, on: server.id) }
        }
    }

    // MARK: - Applying events

    /// Writes a batch in arrival order. Consecutive events of one kind go to
    /// the store together; a delete or a clear acts on what came before it, so
    /// a message that's published and deleted in one poll ends up gone, and
    /// one republished after a delete stays.
    ///
    /// Long runs go in chunks of `storeChunk`, with a cancellation check after
    /// each store call (#99, F-ef17750bfb; #105, F-e56004b513): one upsert of
    /// a 16 MB poll, or a call for each of its deletes, kept the store from
    /// every other server, and past this server's deadline. It only stops
    /// between events, in order, so the marker never passes a delete or
    /// clear that wasn't applied (#89), and the next catch-up carries on.
    ///
    /// Trims the topic to `messagesPerTopic` for every chunk's worth of new
    /// messages, and at the end (#52). Not only at the end: messages that
    /// share one time are trimmed by id, and a whole poll of them held the
    /// store too (#105, X-1a632b575f). Here rather than inside `upsert`, so the files a trim
    /// orphans go to `didRemove` like a delete's, and the extension's upsert
    /// stays as small as it is: the next prune trims what it adds.
    ///
    /// `advancesSyncMarker` is false for a live message of a topic in
    /// `topicsBehind` (#100).
    ///
    /// Returns whether the panes may have something new to show: false only
    /// for clears that marked nothing (#136).
    @discardableResult
    private func apply(_ batch: [NtfyMessage], to subscriptionID: UUID, advancesSyncMarker: Bool) async throws -> Bool {
        var mayHaveChanged = false
        var run: [NtfyMessage] = []
        var untrimmed = 0
        func trim() async throws {
            guard untrimmed > 0 else { return }
            untrimmed = 0
            let trimmed = try await messages.trim(subscriptionID: subscriptionID, keeping: messagesPerTopic)
            if trimmed.messageCount > 0 { didRemove(trimmed) }
        }
        func flush() async throws {
            guard let kind = run.first?.event else { return }
            switch kind {
            case .messageDelete:
                didRemove(try await messages.deleteMessages(deletedAt: Self.newestTimes(run), subscriptionID: subscriptionID))
                mayHaveChanged = true
            case .messageClear:
                if try await messages.markRead(clearedAt: Self.newestTimes(run), subscriptionID: subscriptionID) {
                    mayHaveChanged = true
                }
            default:
                mayHaveChanged = true
                let result = try await messages.upsert(run, subscriptionID: subscriptionID, advancesSyncMarker: advancesSyncMarker)
                untrimmed += result.inserted.count
                if !result.supersededAttachmentPaths.isEmpty {
                    didRemove(RemovalResult(attachmentLocalPaths: result.supersededAttachmentPaths))
                }
            }
            run.removeAll()
            if untrimmed >= Self.storeChunk { try await trim() }
        }
        for message in batch {
            guard [.message, .messageDelete, .messageClear].contains(message.event) else { continue }
            if let kind = run.first?.event, kind != message.event || run.count >= Self.storeChunk {
                try await flush()
                if Task.isCancelled {
                    // What's stored counts towards the cap all the same.
                    try await trim()
                    throw CancellationError()
                }
            }
            run.append(message)
        }
        try await flush()
        try await trim()
        return mayHaveChanged
    }

    /// Each sequence's newest event time in a run of deletes or clears. An
    /// older one of the same kind would change nothing after it.
    private static func newestTimes(_ run: [NtfyMessage]) -> [String: Date] {
        Dictionary(run.map { ($0.effectiveSequenceID, $0.time) }, uniquingKeysWith: max)
    }

    /// The most events one store call takes. The store looks ids up in
    /// batches of the same size.
    static let storeChunk = 500

    // MARK: - Helpers

    private func loadSubscriptions() async -> ([ServerSnapshot], [SubscriptionSnapshot])? {
        guard let servers = try? await subscriptions.servers(),
              let all = try? await subscriptions.subscriptions() else { return nil }
        // Forget servers that have gone.
        for id in serverStates.keys where !servers.contains(where: { $0.id == id }) {
            serverStates[id] = nil
        }
        for id in slowCatchUps.keys where !servers.contains(where: { $0.id == id }) {
            slowCatchUps[id] = nil
        }
        missedMessages.retain(Set(all.map(\.id)))
        return (servers, all)
    }

    /// For a server stored before `NtfyServerURL` refused its address (#121).
    /// It isn't contacted, and nothing of it is removed.
    static let unusableAddress = SyncProblem.other(
        "Pondping can't use this server's address, so its topics no longer update. The messages already here are kept. To get new ones, add the server again with the right address."
    )

    private func api(for server: ServerSnapshot) -> (any NtfyAPI)? {
        guard let url = try? NtfyServerURL(server.baseURL) else { return nil }
        let stored = server.authKind == .none ? nil : (try? credentials.load(for: url)) ?? nil
        return makeAPI(url, stored)
    }

}

nonisolated extension SyncEngine.ServerState {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}
