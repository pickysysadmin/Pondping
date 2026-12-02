//
//  ReadSyncSender.swift
//  Pondping
//

import Foundation

/// Sends the reader's reads to their ntfy server as clears, so the web app
/// and Pondping on their other devices mark the same messages read (#28).
///
/// **The other direction already worked.** `SyncEngine` turns a
/// `message_clear` from the server into read state (#6). This is the half
/// that tells the server.
///
/// **Why an outbox.** The store queues a `PendingClear` in the same save as
/// the read (`SwiftDataStore.setRead`, `markAllRead`). This drains the queue,
/// one request at a time, newest message first. A mark-all can be hundreds of
/// requests against a server that allows a burst of about 60 and then one
/// every 5 seconds (ntfy's default visitor limit). The device can also be
/// offline. Rows in the store survive both, and a quit.
///
/// **What a response means:**
/// - 2xx: sent, so the row goes.
/// - 401/403: the credentials can read but not write. The row goes, and the
///   rest of that topic's are dropped for this launch without asking again.
///   It's read-only by the server's choice, not an error to show.
/// - 404/405: a server older than ntfy 2.16, which has no clear route. The
///   same, for the whole server.
/// - Any other refusal that retrying can't fix: the row goes.
/// - 429, 5xx or no network: everything stays, and a retry is scheduled with
///   a growing delay. The whole drain stops rather than skipping ahead, so a
///   rate limit isn't hammered by the next row.
///
/// **Switched off** (`AppSettings.syncsReadState`), the queue is emptied
/// without sending, so turning it back on doesn't send a backlog of old
/// reads.
@MainActor
final class ReadSyncSender {

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    private let credentials: any NtfyCredentialStoring
    private let makeAPI: NtfyAPIFactory
    private let isEnabled: @MainActor () -> Bool
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void

    /// One drain at a time, and the calls that arrive during one share the
    /// next. Reads land in bursts (a scroll, a mark-all).
    private var coalesced: CoalescedReload?
    /// Subscriptions whose credentials can't write, for this launch.
    private var refusedSubscriptions: Set<UUID> = []
    /// Servers without the clear route, for this launch.
    private var unsupportedServers: Set<UUID> = []
    private var retryTask: Task<Void, Never>?
    /// Retryable failures in a row, which picks the next delay.
    private var failures = 0

    /// Rows read per store fetch.
    static let batchSize = 50

    /// The default backoff: half a minute up to ten. ntfy refills one
    /// request every 5 s, so the first retry already has a few to spend.
    static let defaultRetryDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)]

    init(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        isEnabled: @escaping @MainActor () -> Bool,
        retryDelays: [Duration] = ReadSyncSender.defaultRetryDelays,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.subscriptions = subscriptions
        self.messages = messages
        self.credentials = credentials
        self.makeAPI = makeAPI
        self.isEnabled = isEnabled
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.coalesced = CoalescedReload { [weak self] in await self?.drain() }
    }

    /// Sends what's queued. Cheap when the queue is empty (one fetch), so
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
            try? await messages.removeAllPendingClears()
            return
        }
        while true {
            // Per batch, so a topic subscribed to during a long drain is
            // found rather than taken for one that's gone.
            guard let servers = try? await subscriptions.servers(),
                  let all = try? await subscriptions.subscriptions(),
                  let batch = try? await messages.pendingClears(limit: Self.batchSize),
                  !batch.isEmpty
            else { return }
            let serversByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let subscriptionsByID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var apis: [UUID: any NtfyAPI] = [:]
            var finished: [PendingClearSnapshot] = []

            for clear in batch {
                guard isEnabled() else {
                    try? await messages.removeAllPendingClears()
                    return
                }
                guard let subscription = subscriptionsByID[clear.subscriptionID],
                      let server = serversByID[subscription.serverID],
                      !refusedSubscriptions.contains(subscription.id),
                      !unsupportedServers.contains(server.id),
                      let api = apis[server.id] ?? api(for: server)
                else {
                    finished.append(clear)
                    continue
                }
                apis[server.id] = api

                switch await send(clear, topic: subscription.topic, with: api) {
                case .sent, .dropped:
                    finished.append(clear)
                case .refused:
                    refusedSubscriptions.insert(subscription.id)
                    finished.append(clear)
                case .unsupported:
                    unsupportedServers.insert(server.id)
                    finished.append(clear)
                case .retryLater:
                    try? await messages.removePendingClears(finished)
                    scheduleRetry()
                    return
                }
            }

            failures = 0
            // A failed removal would hand back the same batch forever, so
            // stop. The next trigger tries again.
            do {
                try await messages.removePendingClears(finished)
            } catch {
                return
            }
        }
    }

    private func send(_ clear: PendingClearSnapshot, topic: String, with api: any NtfyAPI) async -> Outcome {
        do {
            try await api.clear(topic: topic, sequenceID: clear.sequenceID)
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
            // `URLError` (offline, timed out) and cancellation.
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
