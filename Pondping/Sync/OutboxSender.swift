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
/// - 403 because the server's terms of service aren't accepted (#145): kept
///   and tried again, like a 429. The reader can put that right.
/// - 404/405: a server older than ntfy 2.16, which has neither route. The
///   same, for the whole server.
/// - Any other refusal that retrying can't fix: the row is done.
/// - 429, 5xx, no network, or no answer within `sendDeadline`: everything for
///   that server stays, and a retry is scheduled with a growing delay. The
///   rest of its rows are skipped for this drain, so a rate limit isn't
///   hammered by the next row.
///
/// **Nothing goes out before its topic is caught up** (#123): an update
/// waiting on the server cancels the row for its sequence once it's stored.
/// `isHeld` says so, for both outboxes, and `send()` is only ever a request to
/// send what may go. Just before each request the store is also asked whether
/// that exact row is still queued, because an update can arrive during a drain.
///
/// **Each server drains on its own** (#114), so one that refuses (#72), never
/// answers (#81) or takes each request just in time (#103) holds up only its
/// own rows. They used to share one drain, with a budget each.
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
        /// Whether an exact row is still queued.
        var isQueued: @MainActor (OutboxItem) async throws -> Bool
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
    private let lanes: ServerLanes
    /// Whether a topic's rows wait for now, asked before each batch and
    /// before each send. Whoever holds one back calls `send()` when it's let
    /// go.
    private let isHeld: @MainActor (UUID) -> Bool

    /// One drain at a time for each server, and the calls that arrive during
    /// one share the next. Reads land in bursts (a scroll, a mark-all).
    private var drains: [UUID: CoalescedReload] = [:]
    /// Subscriptions whose credentials can't write, for this launch.
    private var refusedSubscriptions: Set<UUID> = []
    /// Servers without the route, for this launch.
    private var unsupportedServers: Set<UUID> = []
    private var retryTasks: [UUID: Task<Void, Never>] = [:]
    /// Each server's retryable failures in a row, which pick its next delay.
    private var failures: [UUID: Int] = [:]

    /// Rows read per store fetch.
    static let batchSize = 50

    /// The default backoff: half a minute up to ten. ntfy refills one
    /// request every 5 s, so the first retry already has a few to spend.
    static let defaultRetryDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)]

    /// The longest one clear or delete may take before its server is
    /// deferred like a 429 (#81, F-975d6dd6ed). Either is a few hundred
    /// bytes each way, so half a minute is a server that isn't answering.
    static let defaultSendDeadline: Duration = .seconds(30)

    init(
        subscriptions: any SubscriptionStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        outbox: Outbox,
        isEnabled: @escaping @MainActor () -> Bool,
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendDeadline: Duration = OutboxSender.defaultSendDeadline,
        lanes: ServerLanes = ServerLanes(),
        isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }
    ) {
        self.lanes = lanes
        self.subscriptions = subscriptions
        self.credentials = credentials
        self.makeAPI = makeAPI
        self.outbox = outbox
        self.isEnabled = isEnabled
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.sendDeadline = sendDeadline
        self.isHeld = isHeld
    }

    /// Sends what's queued. Cheap when the outbox is empty (one fetch), so
    /// callers call it after any change that might have queued something.
    /// Returns once every server's drain that started after the call has
    /// finished, the slowest one's included.
    func send() async {
        guard isEnabled() else {
            try? await outbox.abandonAll()
            return
        }
        guard let first = try? await outbox.pending(1, []), !first.isEmpty,
              let servers = try? await subscriptions.servers() else { return }
        drains = drains.filter { id, _ in servers.contains { $0.id == id } }
        await withTaskGroup { group in
            for server in servers {
                let drain = drains[server.id] ?? CoalescedReload { [weak self] in await self?.drain(server.id) }
                drains[server.id] = drain
                group.addTask { await drain() }
            }
        }
    }

    /// Whether a retry is waiting, for tests.
    var isRetryScheduled: Bool { !retryTasks.isEmpty }

    // MARK: - Draining

    private enum Outcome {
        /// Cancelled or replaced since the batch was read.
        case notQueued
        /// Its topic may have missed something, or the setting was turned off,
        /// since the batch was read.
        case held
        case sent
        case refused
        case unsupported
        case dropped
        case retryLater
    }

    /// Sends one server's rows.
    private func drain(_ serverID: UUID) async {
        while true {
            guard isEnabled() else {
                try? await outbox.abandonAll()
                return
            }
            // Per batch, so a changed sign-in, or a topic subscribed to
            // during a long drain, is seen.
            guard let server = try? await subscriptions.server(id: serverID),
                  let all = try? await subscriptions.subscriptions() else { break }
            // Left out of the fetch, not skipped after it, so they can't fill
            // every batch (#72).
            let left = all.filter { $0.serverID != serverID || isHeld($0.id) }
            guard let batch = try? await outbox.pending(Self.batchSize, Set(left.map(\.id))),
                  !batch.isEmpty else { break }
            let own = Dictionary(
                all.filter { $0.serverID == serverID }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
            )
            let api = api(for: server)
            var finished: [OutboxItem] = []
            var mustRetry = false

            for item in batch {
                guard isEnabled() else {
                    try? await outbox.abandonAll()
                    return
                }
                guard let subscription = own[item.subscriptionID] else {
                    // Its topic is gone, unless it was added since `all` was
                    // read. A failed read leaves the row.
                    if case .some(.none) = try? await subscriptions.subscription(id: item.subscriptionID) {
                        finished.append(item)
                    }
                    continue
                }
                guard let api, !refusedSubscriptions.contains(subscription.id), !unsupportedServers.contains(serverID) else {
                    finished.append(item)
                    continue
                }
                switch await send(item, topic: subscription, with: api) {
                case .sent, .dropped, .notQueued:
                    finished.append(item)
                case .held:
                    continue
                case .refused:
                    refusedSubscriptions.insert(subscription.id)
                    finished.append(item)
                case .unsupported:
                    unsupportedServers.insert(serverID)
                    finished.append(item)
                case .retryLater:
                    mustRetry = true
                }
                if mustRetry { break }
            }

            // A failed removal would hand back the same batch forever, so
            // stop. The next trigger tries again.
            do {
                try await outbox.finish(finished)
            } catch {
                break
            }
            if lanes.isClosed(serverID) { return }
            if mustRetry {
                scheduleRetry(serverID)
                return
            }
            guard !finished.isEmpty else { break }
        }
        failures[serverID] = nil
    }

    private func send(_ item: OutboxItem, topic: SubscriptionSnapshot, with api: any NtfyAPI) async -> Outcome {
        do {
            let (send, deadline) = (outbox.send, sendDeadline)
            let sequenceID = item.sequenceID
            return try await lanes.run(topic.serverID, topic: topic.id) {
                // The last things before the request (#123, F-78988c5751). The
                // hold after the store's answer, since a stream can drop
                // while waiting for it.
                guard try await self.outbox.isQueued(item) else { return .notQueued }
                guard !self.isHeld(topic.id), self.isEnabled() else { return .held }
                try await withDeadline(deadline) { try await send(api, topic.topic, sequenceID) }
                return .sent
            }
        } catch let error as NtfyError {
            switch error {
            case .unauthorized:
                return .refused
            case .termsNotAccepted:
                return .retryLater
            case .httpFailure(let status) where status == 404 || status == 405:
                return .unsupported
            default:
                return error.isRetryable ? .retryLater : .dropped
            }
        } catch {
            // Removed by the reader while this was sent (#103): nothing to
            // try again.
            if lanes.isClosed(topic.serverID, topic: topic.id) { return .dropped }
            // `URLError` (offline, timed out, past the deadline).
            return .retryLater
        }
    }

    private func scheduleRetry(_ serverID: UUID) {
        guard retryTasks[serverID] == nil, !retryDelays.isEmpty else { return }
        let delay = retryDelays[min(failures[serverID] ?? 0, retryDelays.count - 1)]
        failures[serverID, default: 0] += 1
        let sleep = self.sleep
        retryTasks[serverID] = Task { [weak self] in
            try? await sleep(delay)
            self?.retryTasks[serverID] = nil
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
    ///
    /// `isHeld` is true for a topic still to be caught up (#123): the server
    /// gives a clear a later time than an update already waiting there, so
    /// every device would mark the update read, unseen.
    static func readSync(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        isEnabled: @escaping @MainActor () -> Bool,
        retryDelays: [Duration] = OutboxSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendDeadline: Duration = OutboxSender.defaultSendDeadline,
        lanes: ServerLanes = ServerLanes(),
        isHeld: @escaping @MainActor (UUID) -> Bool = { _ in false }
    ) -> OutboxSender {
        OutboxSender(
            subscriptions: subscriptions,
            credentials: credentials,
            makeAPI: makeAPI,
            outbox: Outbox(
                pending: { try await messages.pendingClears(limit: $0, excluding: $1) },
                isQueued: { try await messages.isQueued($0) },
                finish: { try await messages.removePendingClears($0) },
                abandonAll: { try await messages.removeAllPendingClears() },
                send: { api, topic, sequenceID in try await api.clear(topic: topic, sequenceID: sequenceID) }
            ),
            isEnabled: isEnabled,
            retryDelays: retryDelays,
            sleep: sleep,
            sendDeadline: sendDeadline,
            lanes: lanes,
            isHeld: isHeld
        )
    }

    /// Deletes (#42), behind Sync Deletes with Server, which is off by
    /// default. Only deletes older than `undoWindow` go, so an undo in time
    /// never has to be taken back from the server, which can't be done.
    ///
    /// `isHeld` is true for a topic still to be caught up (#99, #123): an update waiting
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
        lanes: ServerLanes = ServerLanes(),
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
                isQueued: { try await messages.isQueued($0) },
                finish: { try await messages.finishPendingDeletes($0) },
                abandonAll: { try await messages.removeAllPendingDeletes() },
                send: { api, topic, sequenceID in try await api.delete(topic: topic, sequenceID: sequenceID) }
            ),
            isEnabled: isEnabled,
            retryDelays: retryDelays,
            sleep: sleep,
            sendDeadline: sendDeadline,
            lanes: lanes,
            isHeld: isHeld
        )
    }
}
