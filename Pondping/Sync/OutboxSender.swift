//
//  OutboxSender.swift
//  Pondping
//

import Foundation

/// Sends what the reader did to their ntfy server, from an outbox in the
/// store: reads as clears (#28), and deletes, when the reader opted in (#42).
/// Two instances, `readSync` and `deleteSync`, one per outbox.
///
/// **The other direction already worked.** `SyncEngine` turns a
/// `message_clear` into read state and a `message_delete` into a removal
/// (#6). This is the half that tells the server.
///
/// **Why an outbox.** The store queues the request in the same save as the
/// change itself (`PendingClear`, and `DeletedMessage.awaitsServerDelete`).
/// This drains it, one request at a time, newest message first. A mark-all
/// can be hundreds of requests against a server that allows a burst of about
/// 60 and then one every 5 seconds (ntfy's default visitor limit). The device
/// can also be offline. Rows in the store survive both, and a quit.
///
/// **What a response means** (both routes have the same wrappers in ntfy's
/// `server/server.go`, so they answer alike):
/// - 2xx: sent, so the row is done.
/// - 401/403: the credentials can read but not write. The row is done, and
///   the rest of that topic's are dropped for this launch without asking
///   again. It's read-only by the server's choice, not an error to show.
/// - 404/405: a server older than ntfy 2.16, which has neither route. The
///   same, for the whole server.
/// - Any other refusal that retrying can't fix: the row is done.
/// - 429, 5xx, no network, or no answer within `sendDeadline`: everything for that server stays, and a retry
///   is scheduled with a growing delay once the drain is done. The rest of
///   that server's rows are skipped for this drain, so a rate limit isn't
///   hammered by the next row. Other servers' rows still go: one server's
///   refusal (or a hostile server choosing it, with a future `time` to keep
///   its rows first) used to end the drain for every server (#72). A
///   server that answered a byte at a time used to hold the drain for days,
///   since it never refused anything (#81).
///
/// **One server's time is bounded too** (#103, F-975d6dd6ed). A server that
/// took each request just inside `sendDeadline` never failed one, and held
/// the others' rows for that long a row. After `serverBudget` its rows wait
/// for the retry, and a slow server's rows go after everyone else's next time.
///
/// **Switched off**, the outbox is emptied without sending, so turning it
/// back on doesn't send a backlog.
@MainActor
final class OutboxSender {

    /// One outbox: where its rows come from and what sending one means.
    struct Outbox {
        /// Up to `limit` rows, newest message first, none for the skipped
        /// subscriptions.
        var pending: @MainActor (_ limit: Int, _ skipping: Set<UUID>) async throws -> [OutboxItem]
        /// Rows that are done with: sent, refused for good, or unwanted.
        var finish: @MainActor ([OutboxItem]) async throws -> Void
        /// Empties the outbox unsent, for when its setting is off.
        var abandonAll: @MainActor () async throws -> Void
        /// The request itself.
        var send: @Sendable (any NtfyAPI, _ topic: String, _ sequenceID: String) async throws -> Void
    }

    private let subscriptions: any SubscriptionStore
    private let credentials: any NtfyCredentialStoring
    private let makeAPI: NtfyAPIFactory
    private let outbox: Outbox
    private let isEnabled: @MainActor () -> Bool
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let sendDeadline: Duration
    private let serverBudget: Duration
    private let serverTime: ServerTime
    private let work: ServerTime.Work
    private let clock = ContinuousClock()
    /// Whether a server's rows wait for now, asked before each batch and
    /// before each send. Whoever holds one back calls `send()` when it's let
    /// go.
    private let isHeld: @MainActor (UUID) -> Bool

    /// One drain at a time, and the calls that arrive during one share the
    /// next. Reads land in bursts (a scroll, a mark-all).
    private var coalesced: CoalescedReload?
    /// Subscriptions whose credentials can't write, for this launch.
    private var refusedSubscriptions: Set<UUID> = []
    /// Servers without the route, for this launch.
    private var unsupportedServers: Set<UUID> = []
    private var retryTask: Task<Void, Never>?
    /// Retryable failures in a row, which picks the next delay.
    private var failures = 0

    /// Rows read per store fetch.
    static let batchSize = 50

    /// The default backoff: half a minute up to ten. ntfy refills one
    /// request every 5 s, so the first retry already has a few to spend.
    static let defaultRetryDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)]

    /// The longest one clear or delete may take before its server is
    /// deferred like a 429 (#81, F-975d6dd6ed). Either is a few hundred
    /// bytes each way, so half a minute is a server that isn't answering.
    static let defaultSendDeadline: Duration = .seconds(30)

    /// The most of one drain a server gets before its rows wait for the
    /// retry (#103).
    static let defaultServerBudget: Duration = .seconds(60)

    init(
        subscriptions: any SubscriptionStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        outbox: Outbox,
        isEnabled: @escaping @MainActor () -> Bool,
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendDeadline: Duration = OutboxSender.defaultSendDeadline,
        serverBudget: Duration = OutboxSender.defaultServerBudget,
        serverTime: ServerTime = ServerTime(),
        work: ServerTime.Work,
        isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }
    ) {
        self.serverBudget = serverBudget
        self.serverTime = serverTime
        self.work = work
        self.subscriptions = subscriptions
        self.credentials = credentials
        self.makeAPI = makeAPI
        self.outbox = outbox
        self.isEnabled = isEnabled
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.sendDeadline = sendDeadline
        self.isHeld = isHeld
        self.coalesced = CoalescedReload { [weak self] in await self?.drain() }
    }

    /// Sends what's queued. Cheap when the outbox is empty (one fetch), so
    /// callers call it after any change that might have queued something.
    /// Returns once a drain that started after the call has finished.
    func send() async {
        await coalesced?()
    }

    /// Whether a retry is waiting, for tests.
    var isRetryScheduled: Bool { retryTask != nil }

    // MARK: - Draining

    private enum Outcome {
        case sent
        case refused
        case unsupported
        case dropped
        case retryLater
    }

    private func drain() async {
        guard isEnabled() else {
            try? await outbox.abandonAll()
            return
        }
        // Servers that asked to be tried later (429, 5xx, no network), or
        // that used up their time (#103). Their rows wait for the retry, and
        // the fetch leaves them out, so the rows queued behind them still go
        // (#72).
        var deferredServers: Set<UUID> = []
        var hasFailure = false
        var tally = ServerTally()
        // Slow servers' rows are left out until the rest are done.
        var isTakingSlow = false
        while true {
            // Per batch, so a topic subscribed to during a long drain is
            // found rather than taken for one that's gone.
            guard let servers = try? await subscriptions.servers(),
                  let all = try? await subscriptions.subscriptions()
            else { return }
            let slow = isTakingSlow ? [] : serverTime.slowServers(work)
            let skipping = Set(all.filter {
                deferredServers.contains($0.serverID) || slow.contains($0.serverID) || isHeld($0.serverID)
            }.map(\.id))
            guard let batch = try? await outbox.pending(Self.batchSize, skipping) else { return }
            guard !batch.isEmpty else {
                if slow.isEmpty { break }
                isTakingSlow = true
                continue
            }
            let serversByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let subscriptionsByID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var apis: [UUID: any NtfyAPI] = [:]
            var finished: [OutboxItem] = []
            let deferredBefore = deferredServers.count

            for item in batch {
                // The batch was read before the sends ahead of this one, and
                // the reader may have removed the topic or server since
                // (#103, F-2dfdbcf7a9). A failed read leaves the row.
                let isFollowed = try? await subscriptions.isFollowed(item.subscriptionID)
                guard isFollowed == true else {
                    if isFollowed == false { finished.append(item) }
                    continue
                }
                guard isEnabled() else {
                    try? await outbox.abandonAll()
                    return
                }
                guard let subscription = subscriptionsByID[item.subscriptionID],
                      let server = serversByID[subscription.serverID],
                      !refusedSubscriptions.contains(subscription.id),
                      !unsupportedServers.contains(server.id),
                      let api = apis[server.id] ?? api(for: server)
                else {
                    finished.append(item)
                    continue
                }
                apis[server.id] = api
                guard !deferredServers.contains(server.id), !isHeld(server.id) else { continue }

                let isShort = serverTime.isShort
                let budget = isShort ? min(serverBudget, BackgroundRefresh.outboxLimit) : serverBudget
                let started = clock.now
                let outcome = await send(
                    item, topic: subscription.topic, with: api,
                    deadline: isShort ? min(sendDeadline, BackgroundRefresh.outboxLimit) : sendDeadline
                )
                tally.add(clock.now - started, for: server.id)
                let used = tally.time(server.id)
                if ServerTime.isSlow(used, of: budget) {
                    serverTime.markSlow(server.id, work)
                } else if outcome == .sent {
                    serverTime.clearSlow(server.id, work)
                }
                if used >= budget { deferredServers.insert(server.id) }

                switch outcome {
                case .sent, .dropped:
                    finished.append(item)
                case .refused:
                    refusedSubscriptions.insert(subscription.id)
                    finished.append(item)
                case .unsupported:
                    unsupportedServers.insert(server.id)
                    finished.append(item)
                case .retryLater:
                    hasFailure = true
                    deferredServers.insert(server.id)
                }
            }

            // A failed removal would hand back the same batch forever, so
            // stop. The next trigger tries again.
            do {
                try await outbox.finish(finished)
            } catch {
                break
            }
            // Every batch either finishes rows or defers a server whose rows
            // the next fetch leaves out. Anything else would fetch the same
            // batch again, so stop rather than spin.
            guard !finished.isEmpty || deferredServers.count > deferredBefore else { break }
        }

        // Running out of time isn't a refusal, so it doesn't add to the
        // backoff: a long mark-all carries on after the shortest wait.
        if !hasFailure { failures = 0 }
        if !deferredServers.isEmpty { scheduleRetry() }
    }

    private func send(_ item: OutboxItem, topic: String, with api: any NtfyAPI, deadline: Duration) async -> Outcome {
        do {
            let send = outbox.send
            let sequenceID = item.sequenceID
            try await withDeadline(deadline) { try await send(api, topic, sequenceID) }
            return .sent
        } catch let error as NtfyError {
            switch error {
            case .unauthorized:
                return .refused
            case .httpFailure(let status) where status == 404 || status == 405:
                return .unsupported
            default:
                return error.isRetryable ? .retryLater : .dropped
            }
        } catch {
            // `URLError` (offline, timed out, past `deadline`) and
            // cancellation.
            return .retryLater
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil, !retryDelays.isEmpty else { return }
        let delay = retryDelays[min(failures, retryDelays.count - 1)]
        failures += 1
        let sleep = self.sleep
        retryTask = Task { [weak self] in
            try? await sleep(delay)
            self?.retryTask = nil
            await self?.send()
        }
    }

    private func api(for server: ServerSnapshot) -> (any NtfyAPI)? {
        guard let url = try? NtfyServerURL(server.baseURL) else { return nil }
        let stored = server.authKind == .none ? nil : (try? credentials.load(for: url)) ?? nil
        return makeAPI(url, stored)
    }
}

// MARK: - The two outboxes

extension OutboxSender {

    /// Reads as clears (#28), behind Sync Read Status with Server.
    static func readSync(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        isEnabled: @escaping @MainActor () -> Bool,
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendDeadline: Duration = OutboxSender.defaultSendDeadline,
        serverBudget: Duration = OutboxSender.defaultServerBudget,
        serverTime: ServerTime = ServerTime()
    ) -> OutboxSender {
        OutboxSender(
            subscriptions: subscriptions,
            credentials: credentials,
            makeAPI: makeAPI,
            outbox: Outbox(
                pending: { try await messages.pendingClears(limit: $0, excluding: $1) },
                finish: { try await messages.removePendingClears($0) },
                abandonAll: { try await messages.removeAllPendingClears() },
                send: { api, topic, sequenceID in try await api.clear(topic: topic, sequenceID: sequenceID) }
            ),
            isEnabled: isEnabled,
            retryDelays: retryDelays,
            sleep: sleep,
            sendDeadline: sendDeadline,
            serverBudget: serverBudget,
            serverTime: serverTime,
            work: .readSync
        )
    }

    /// Deletes (#42), behind Sync Deletes with Server, which is off by
    /// default. Only deletes older than `undoWindow` go, so an undo in time
    /// never has to be taken back from the server, which can't be done.
    ///
    /// `isHeld` is true for a server still to be caught up (#99): an update waiting
    /// there cancels the delete of its sequence once it's stored.
    static func deleteSync(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        isEnabled: @escaping @MainActor () -> Bool,
        undoWindow: Duration,
        now: @escaping @Sendable () -> Date = { .now },
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendDeadline: Duration = OutboxSender.defaultSendDeadline,
        serverBudget: Duration = OutboxSender.defaultServerBudget,
        serverTime: ServerTime = ServerTime(),
        isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }
    ) -> OutboxSender {
        let window = TimeInterval(undoWindow.components.seconds)
            + TimeInterval(undoWindow.components.attoseconds) / 1e18
        return OutboxSender(
            subscriptions: subscriptions,
            credentials: credentials,
            makeAPI: makeAPI,
            outbox: Outbox(
                pending: { limit, skipping in
                    try await messages.pendingDeletes(
                        deletedBefore: now().addingTimeInterval(-window), limit: limit, excluding: skipping
                    )
                },
                finish: { try await messages.finishPendingDeletes($0) },
                abandonAll: { try await messages.removeAllPendingDeletes() },
                send: { api, topic, sequenceID in try await api.delete(topic: topic, sequenceID: sequenceID) }
            ),
            isEnabled: isEnabled,
            retryDelays: retryDelays,
            sleep: sleep,
            sendDeadline: sendDeadline,
            serverBudget: serverBudget,
            serverTime: serverTime,
            work: .deleteSync,
            isHeld: isHeld
        )
    }
}
