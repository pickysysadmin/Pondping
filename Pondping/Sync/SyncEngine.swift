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
    /// Not `ServerTime`'s marks, which only decide who goes last: one can stay
    /// for weeks, and be about attachments. Not saved either: the next launch
    /// catches up anyway, and measures again.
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

    /// The limits while iOS's background time is running (#103).
    private let shortTime: ShortTime
    /// Knows whose last catch-up was slow. The next refresh polls those
    /// after every other server, so a server that trickles its answers costs
    /// the others no more than one deadline, once (#81).
    private let serverTime: ServerTime
    /// Topics whose server left messages out of a catch-up (#109).
    private let missedMessages: MissedMessages
    @ObservationIgnored private let clock = ContinuousClock()

    private var streamTasks: [UUID: Task<Void, Never>] = [:]
    /// Servers whose stream was opened and that haven't been caught up since.
    /// Queued server deletes wait for these (#99, X-472e587e9f): an update
    /// published while the app was away cancels the delete of its sequence,
    /// but only once it has been fetched. Empty while not live, so background
    /// refresh, which catches up first anyway, sends as before.
    @ObservationIgnored private var serversAwaitingCatchUp: Set<UUID> = []
    /// Set while `startLive()` reads which streams to open: until then, any
    /// server may turn out to need a catch-up.
    @ObservationIgnored private var isOpeningStreams = false
    /// Called when a server no longer awaits its catch-up, to send what
    /// waited for it. Set after `init`, because the delete outbox it calls
    /// asks this engine `isAwaitingCatchUp`.
    @ObservationIgnored var didCatchUp: @MainActor () -> Void = {}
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
        shortTime: ShortTime = ShortTime()
    ) {
        self.serverTime = serverTime
        self.missedMessages = missedMessages
        self.shortTime = shortTime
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
    /// F-a865219ce5). `serverDeadline` is four times all of it, so one server
    /// kept the steps after catch-up from ever starting. A server cut off here
    /// keeps what its finished topics brought.
    nonisolated struct ShortTime: Sendable {
        var server: Duration = .seconds(5)
        var total: Duration = .seconds(10)
    }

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
        let limit = serverTime.isShort && isRefreshWantedInFront ? shortTime.total : nil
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
        guard let (servers, _) = await loadSubscriptions() else { return }

        // One server after another. That was for memory, when each poll could
        // hold 16 MB (#48); since polls are stored as they arrive it needn't
        // be, and #114's lanes replace it. Each gets a deadline, and a server
        // that was slow last time goes last (#81, F-a865219ce5). Before, one
        // server trickling its poll held this loop, and every refresh joined
        // to it (pull-to-refresh, background refresh, the Mac's scheduler),
        // for days.
        let slow = serverTime.slowServers(.catchUp)
        var queue = servers.map(\.id).filter { !slow.contains($0) } + slow
        var unfinished: [UUID] = []
        var tally = ServerTally()
        let started = clock.now
        while true {
            if queue.isEmpty {
                // The reader joined after a short deadline cut some servers
                // off. They're owed the full one.
                guard isRefreshWantedInFront, !unfinished.isEmpty else { break }
                queue = unfinished
                unfinished = []
            }
            // Asked for each server, since the reader can join part way.
            let isShort = serverTime.isShort && !isRefreshWantedInFront
            var limit = serverDeadline
            if isShort {
                let left = shortTime.total - (clock.now - started)
                guard left > .zero else {
                    unfinished += queue
                    break
                }
                limit = min(shortTime.server, left)
            }
            // Read again each time (#103, F-e10a5ff42f): the reader may have
            // removed the server while the ones before it were polled.
            guard let (server, topics) = await currentTopics(of: queue.removeFirst()), !topics.isEmpty else { continue }
            // Read before the poll (#111): one that began in the background
            // isn't the reader's, even if they join part way.
            let isInFront = isRefreshWantedInFront
            let turnStarted = clock.now
            let outcome = await catchUpWithinDeadline(server, topics, limit: limit, isShort: isShort, tally: &tally)
            // Out of background time (#89). No reload either: it can send to
            // the relay and start a download sweep, and coming to the front
            // reloads the panes anyway.
            if Task.isCancelled { return }
            if isInFront { noteCatchUp(of: server.id, took: clock.now - turnStarted) }
            switch outcome {
            case .finished:
                finishCatchUp(server.id)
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
                unfinished.append(server.id)
            }
        }
        hasUnfinishedServers = !unfinished.isEmpty
        guard !Task.isCancelled else { return }
        await didChangeStore()

        // A pull-to-refresh is how the reader says "try again", so a stream
        // that had given up gets another go. From a fresh read (#103,
        // F-e10a5ff42f): a server removed during the polls above has no stream
        // either, and used to get a new one from the old list. This also
        // forgets the state such a server was given above.
        guard let (current, topics) = await loadSubscriptions(), isLive else { return }
        for server in current where streamTasks[server.id] == nil || state(for: server.id).isFailed {
            openStream(server, topics.filter { $0.serverID == server.id })
        }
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
    /// Decides whether the server goes last next time, by the time it used
    /// (#103, X-a69564f27d). Running past the deadline used to be the only
    /// thing that counted, so one that gave up or answered just before it was
    /// cleared instead, and went first every time. If iOS ends the refresh
    /// (#89), the server being polled is marked only if none used more time:
    /// often it was just the one after the slow one.
    private func catchUpWithinDeadline(
        _ server: ServerSnapshot,
        _ topics: [SubscriptionSnapshot],
        limit: Duration,
        isShort: Bool,
        tally: inout ServerTally
    ) async -> CatchUpOutcome {
        let started = clock.now
        let outcome: CatchUpOutcome
        do {
            let problem = try await withDeadline(limit) { await self.catchUp(server, topics) }
            outcome = Task.isCancelled ? .cutShort : problem.map(CatchUpOutcome.failed) ?? .finished
        } catch {
            outcome = Task.isCancelled || isShort ? .cutShort : .failed(SyncProblem(error))
        }
        tally.add(clock.now - started, for: server.id)
        let isSlow = ServerTime.isSlow(tally.time(server.id), of: isShort ? shortTime.server : serverDeadline)
        if isSlow || (Task.isCancelled && tally.usedMost(server.id)) {
            serverTime.markSlow(server.id, .catchUp)
        } else if case .cutShort = outcome {
            // Cut off by the time others used, so it keeps its place.
        } else {
            serverTime.clearSlow(server.id, .catchUp)
        }
        return outcome
    }

    /// Polls one server's subscriptions in turn. Returns the problem that
    /// stopped it, if any. A 403 or a 400 is a problem with one topic,
    /// recorded in `topicProblems`, and the rest carry on (#58). Anything
    /// else (a 401, an unreachable server) would fail every topic the same
    /// way, so it stops.
    private func catchUp(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot]) async -> SyncProblem? {
        guard let api = api(for: server) else { return .other("The server's address is invalid.") }
        for subscription in topics {
            do {
                // Removed since `topics` was read (#103).
                guard try await subscriptions.isFollowed(subscription.id) else { continue }
                try await catchUp(subscription, api)
                topicProblems[subscription.id] = nil
            } catch is CancellationError {
                return nil
            } catch {
                // Removed while it was polled: the store has nowhere to put
                // the answer, which isn't the server's problem.
                if (try? await subscriptions.isFollowed(subscription.id)) == false { continue }
                let problem = SyncProblem(error)
                if problem == .forbidden || error as? NtfyError == .httpFailure(status: 400) {
                    topicProblems[subscription.id] = problem
                    continue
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
    /// further each time.
    private func catchUp(_ subscription: SubscriptionSnapshot, _ api: any NtfyAPI) async throws {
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
                return
            }
            // Nothing to carry on from (one endless line), or no further than
            // last time. Asking again would get the same answer.
            guard let last = progress.last, since != .id(last.id) else { return }
            try await messages.resumeSync(after: last, subscriptionID: subscription.id)
            since = .id(last.id)
        }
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
            guard try await subscriptions.isFollowed(subscription.id) else {
                throw PersistenceError.subscriptionNotFound(subscription.id)
            }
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
            var tally = ServerTally()
            let outcome = await catchUpWithinDeadline(server, added, limit: serverDeadline, isShort: false, tally: &tally)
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
        isOpeningStreams = true
        defer { isOpeningStreams = false }
        guard let (servers, all) = await loadSubscriptions() else { return }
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
        serversAwaitingCatchUp = []
        for id in serverStates.keys where !(serverStates[id]?.isFailed ?? false) {
            serverStates[id] = .idle
        }
    }

    /// Reopens one server's stream with its current topics, after a
    /// subscribe, an unsubscribe or a change of credentials. A no-op while
    /// not live, beyond forgetting a removed server.
    func reconnect(serverID: UUID) async {
        streamTasks.removeValue(forKey: serverID)?.cancel()
        guard let server = try? await subscriptions.server(id: serverID) else {
            serverStates[serverID] = nil
            slowCatchUps[serverID] = nil
            serversAwaitingCatchUp.remove(serverID)
            serverTime.forget(serverID)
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
        let topics = all.filter { $0.serverID == serverID }
        guard isLive else { return }
        openStream(server, topics)
    }

    private func openStream(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot]) {
        streamTasks.removeValue(forKey: server.id)?.cancel()
        let streamed = topics.filter { topicProblems[$0.id] != .forbidden }
        guard !streamed.isEmpty, let api = api(for: server) else {
            serverStates[server.id] = .idle
            // Nothing left to catch up, so nothing would replace it (#111).
            slowCatchUps[server.id] = nil
            finishCatchUp(server.id)
            return
        }
        serverStates[server.id] = .connecting
        serversAwaitingCatchUp.insert(server.id)
        // Opened here rather than inside the task, so the connection exists
        // as soon as this returns and the tests can drive it at once.
        let events = api.events(topics: streamed.map(\.topic).sorted())
        streamTasks[server.id] = Task { [weak self] in
            await self?.runStream(server, streamed, api, events)
        }
    }

    /// Whether a server's queued deletes should wait (see
    /// `serversAwaitingCatchUp`).
    func isAwaitingCatchUp(_ serverID: UUID) -> Bool {
        isOpeningStreams || serversAwaitingCatchUp.contains(serverID)
    }

    /// Lets a server's queued deletes go. Also after a catch-up that failed
    /// or a stream that gave up: they'd otherwise wait for good on a server
    /// that takes a delete but refuses a read.
    private func finishCatchUp(_ serverID: UUID) {
        guard serversAwaitingCatchUp.remove(serverID) != nil else { return }
        didCatchUp()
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
                if mayHaveGap { topics.forEach { markBehind($0.id) } }
                let behind = topics.filter {
                    topicsBehind[$0.id] != nil && (isFirstConnection || topicProblems[$0.id] == nil)
                }
                isFirstConnection = false
                mayHaveGap = false
                if !behind.isEmpty {
                    let started = clock.now
                    _ = await catchUp(server, behind)
                    // Cancelled, a newer stream has its own catch-up to do.
                    if !Task.isCancelled {
                        // A few topics' time says nothing about the rest (#111).
                        if behind.count == topics.count {
                            noteCatchUp(of: server.id, took: clock.now - started)
                        }
                        finishCatchUp(server.id)
                    }
                    await didChangeStore()
                }
            case .message(let message):
                // A multi-topic stream says which topic each message is for.
                guard let subscriptionID = byTopic[message.topic] else { continue }
                do {
                    try await apply(
                        [message],
                        to: subscriptionID,
                        advancesSyncMarker: topicsBehind[subscriptionID] == nil
                    )
                    // Not awaited (#17): the next message is applied while the
                    // panes reload, and the app's `CoalescedReload` folds a
                    // burst's reloads into one or two instead of one apiece.
                    Task { await didChangeStore() }
                } catch {
                    // A store write failing is rare and not the server's
                    // fault. The next catch-up re-fetches the message, as long
                    // as the ones after it don't move the marker (#100).
                    markBehind(subscriptionID)
                }
            case .disconnected(let error, _):
                mayHaveGap = true
                serverStates[server.id] = .reconnecting(SyncProblem(error))
            case .failed(let error):
                let problem = SyncProblem(error)
                if problem == .forbidden {
                    await isolateForbiddenTopics(server, topics, api)
                } else {
                    serverStates[server.id] = .failed(problem)
                    finishCatchUp(server.id)
                }
                return
            }
        }
    }

    /// A 403 on a multi-topic stream doesn't say which topic was refused, so
    /// each is polled once to find out. The refused ones are flagged and the
    /// stream reopens without them.
    private func isolateForbiddenTopics(_ server: ServerSnapshot, _ topics: [SubscriptionSnapshot], _ api: any NtfyAPI) async {
        var refusedAny = false
        for subscription in topics {
            // Cancelled when the server or a topic is removed (#103).
            if Task.isCancelled { return }
            do {
                try await api.checkAccess(topic: subscription.topic)
            } catch where SyncProblem(error) == .forbidden {
                topicProblems[subscription.id] = .forbidden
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
            serverStates[server.id] = .failed(.forbidden)
            finishCatchUp(server.id)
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
    private func apply(_ batch: [NtfyMessage], to subscriptionID: UUID, advancesSyncMarker: Bool) async throws {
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
            case .messageClear:
                try await messages.markRead(clearedAt: Self.newestTimes(run), subscriptionID: subscriptionID)
            default:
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

    /// One server and its topics as they are now, or nil if it's gone.
    private func currentTopics(of serverID: UUID) async -> (ServerSnapshot, [SubscriptionSnapshot])? {
        guard let server = try? await subscriptions.server(id: serverID),
              let all = try? await subscriptions.subscriptions() else { return nil }
        return (server, all.filter { $0.serverID == serverID })
    }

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
