//
//  PushRegistrar.swift
//  Pondping
//

import Foundation
import Observation
import UserNotifications

/// Keeps the relay's registration for this device in step with the
/// subscriptions (#12).
///
/// The relay holds, per APNs token, exactly the set of hashes the last
/// `PUT /v1/registrations` sent. So rather than wiring a call into every place
/// a subscription can change (subscribe, unsubscribe, remove a server, mute),
/// the registrar recomputes the set after every store change and sends it when
/// it differs from what the relay last accepted. On launch, and when the token
/// or the relay URL changes, it sends whatever the set is, which also resets
/// the relay's 60-day expiry.
///
/// Registrations are serialised: one at a time, and a change during a send is
/// picked up by one more pass after it. They run in a task of their own, so a
/// caller that gives up (the push check's deadline) doesn't abort a send others
/// rely on (#102). Nothing outside this class should wait for one before
/// unrelated work: the relay decides how long it takes, up to minutes. The
/// `DELETE`s to old relays run beside it for the same reason.
/// `429` and `5xx` are retried with backoff, as
/// the relay asks, except `503 over_capacity`, which waits until the relay's
/// `Retry-After` has passed and then goes again when the app comes to the front
/// or background refresh runs (#37). Any other `4xx` is a bug and shows in
/// Settings.
@MainActor
@Observable
final class PushRegistrar {

    enum Status: Equatable {
        /// No APNs token yet: notifications not allowed, still registering
        /// with APNs, or a test run.
        case waitingForToken
        case registering
        case registered(topicCount: Int)
        /// The relay's daily registration budget is spent (#37). Not a
        /// failure: a registration it holds keeps getting pushes, which is
        /// what `stillRegistered` says, so Settings stays calm about it.
        /// `retryAt` is when Pondping sends again.
        case atCapacity(stillRegistered: Bool, retryAt: Date)
        case failed(String)

        /// What Settings and the push check show, or nil when all is well.
        func problem(now: Date = .now) -> String? {
            switch self {
            case .failed(let message): message
            case .atCapacity(let stillRegistered, let retryAt):
                PushRegistrar.capacityMessage(stillRegistered: stillRegistered, retryAt: retryAt, now: now)
            case .waitingForToken, .registering, .registered: nil
            }
        }
    }

    private(set) var status: Status = .waitingForToken
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    /// The token in hex, once APNs has given one.
    private(set) var token: String?

    private let subscriptions: any SubscriptionStore
    private let relayURL: @MainActor () -> URL
    private let makeClient: @MainActor (URL) -> RelayClient
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Where the last accepted registration's time is kept, for background
    /// refresh's keep-fresh (#13). Nil in tests that don't care.
    private let storage: (any SettingsStoring)?
    private let now: () -> Date
    private var tokenWaiters: [CheckedContinuation<Void, Never>] = []

    /// What the relay last accepted, so an unchanged set isn't sent again.
    private var accepted: (token: String, url: URL, hashes: [String])?
    /// Hashes registered on top of the subscriptions': the push health
    /// check's throwaway topic while a check runs (#13).
    private var temporaryHashes: [String] = []
    private var isSending = false
    /// Callers waiting for the send under way, and any passes it triggers, to
    /// finish. Streams rather than `CheckedContinuation`s, which ignore
    /// cancellation: the push check's deadline had no effect while a pass
    /// waited out a `429` (#102, X-fa65bce1c6).
    private var idleWaiters: [AsyncStream<Void>.Continuation] = []
    private var needsAnotherPass = false
    private var forceNextPass = false
    /// A `PUT` was sent and hasn't been followed by an accepted one, so what
    /// the relay holds isn't known (#102, X-fb25c491d4). It may have applied a
    /// `PUT` whose answer was lost, so until one succeeds `accepted` can't be
    /// used to skip a send, and `retryIfDue` sends again. In memory only,
    /// because a relaunch sends anyway.
    private var isSendOwed = false
    /// The wait before a retry, for a move to another relay to end early.
    private var retryWait: Task<Void, Never>?
    /// The relay the current pass is registering with, which must get no
    /// `DELETE` meanwhile: arriving in the wrong order, it would undo the
    /// `PUT`, or be undone by it (#85).
    private var registeringURL: URL?
    /// Set by `503 over_capacity` (#37): no send to `url` before `date`, since
    /// the relay would refuse it and the refusal still costs it a request.
    /// In memory only, because a relaunch sends anyway, and costs one request.
    private var capacityWait: (url: URL, date: Date)?
    /// The tokens the relay in use has been sent, mirrored to `storage`, so
    /// that a later `DELETE` names those and never a token it wasn't given
    /// (#102, F-2e741c7bba).
    private var sentTokens: SentTokens?
    /// Relays the reader moved away from that haven't yet answered a
    /// `DELETE` with a 2xx (#85, X-068b3e2c25), oldest first, mirrored to
    /// `storage`. Saved so a failed `DELETE`, or one there was no token for,
    /// is sent again on a later pass or launch instead of leaving the old
    /// relay holding the token and hashes until its 60-day expiry.
    private var pendingUnregisters: [PendingUnregister]
    /// No `DELETE` to a relay before this, after a failed one: a store
    /// change runs a pass, and a dead relay shouldn't get a request per
    /// message. In memory only, so a launch tries at once.
    private var unregisterNotBefore: [URL: Date] = [:]
    /// Works through `pendingUnregisters`, beside registrations.
    private var unregistering: Task<Void, Never>?
    /// The `DELETE` on its way, for a `PUT` to the same relay to wait for.
    private var deleting: (url: URL, request: Task<RelayError?, Never>)?

    /// Delays between attempts after a retryable failure.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120)]

    init(
        subscriptions: any SubscriptionStore,
        relayURL: @escaping @MainActor () -> URL,
        makeClient: @escaping @MainActor (URL) -> RelayClient = { RelayClient(baseURL: $0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        storage: (any SettingsStoring)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.subscriptions = subscriptions
        self.relayURL = relayURL
        self.makeClient = makeClient
        self.sleep = sleep
        self.storage = storage
        self.now = now
        self.pendingUnregisters = PendingUnregister.load(from: storage)
        self.sentTokens = SentTokens.load(from: storage)
    }

    static let lastRegisteredKey = "ca.pickysysadmin.Pondping.push.lastRegisteredAt"
    static let pendingUnregistersKey = "ca.pickysysadmin.Pondping.push.pendingUnregisters"
    static let sentTokensKey = "ca.pickysysadmin.Pondping.push.sentTokens"
    /// More than one only while a new token's `PUT` hasn't been accepted.
    static let maxSentTokens = 4
    /// The most old registrations remembered. A reader moving between more relays
    /// than this before any of them answers is unlikely, and the oldest is
    /// the one closest to forgetting the device on its own.
    static let maxPendingUnregisters = 8
    /// How long a failed `DELETE` waits before a store change sends it again.
    static let unregisterRetryDelay: TimeInterval = 15 * 60
    /// Well inside the relay's 60-day expiry, and rare enough that background
    /// refreshes don't spend the shared relay's request budget (#20).
    static let staleAfter: TimeInterval = 7 * 24 * 60 * 60
    /// The relay forgets a token it hasn't heard from in this long.
    static let relayExpiry: TimeInterval = 60 * 24 * 60 * 60
    /// The relay's budget resets daily, so a longer `Retry-After` is a bug,
    /// and following it would leave the device unregistered for days.
    static let maxCapacityWait: TimeInterval = 24 * 60 * 60

    // MARK: - Authorization

    /// Asks for alerts, badges and sounds, then registers with APNs. The
    /// system shows its prompt only the first time; after that this just
    /// reads the answer. `registerForRemoteNotifications` is called whatever
    /// the answer, because the token is tied to the app, not to the
    /// permission, and a later "Allow" in Settings then works at once.
    func requestAuthorizationAndRegister(registerForRemote: @MainActor () -> Void) async {
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        await refreshAuthorization()
        registerForRemote()
    }

    /// Adds critical alerts to the permission (#15). Called only when the
    /// reader turns them on for a topic, never at launch: the prompt has to
    /// follow their choice. Requesting `.criticalAlert` without Apple's
    /// entitlement does nothing useful, so a build without the flag never
    /// asks. Returns whether the system now allows critical alerts.
    func requestCriticalAlertAuthorization() async -> Bool {
        guard CriticalAlerts.isEnabledInBuild else { return false }
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert])
        await refreshAuthorization()
        return await center.notificationSettings().criticalAlertSetting == .enabled
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    // MARK: - Events

    /// From the app delegate. Always sends: a new token has no registration.
    func didRegister(deviceToken: Data) async {
        token = deviceToken.hexString
        resumeTokenWaiters()
        await sync(force: true)
    }

    // MARK: - Background refresh (#13)

    /// True when the relay hasn't accepted a registration from this device in
    /// `staleAfter`, or never has.
    var isRegistrationStale: Bool {
        guard let last = storage?.double(forKey: Self.lastRegisteredKey) else { return true }
        return now().timeIntervalSince1970 - last > Self.staleAfter
    }

    /// Resets the relay's 60-day expiry for a device whose app is seldom
    /// opened. A background launch has no token until it asks APNs, so it asks
    /// and waits a few seconds; the token's arrival sends the registration.
    func keepFresh(registerForRemote: @MainActor () -> Void, tokenTimeout: Duration = .seconds(10)) async {
        await refreshRegistration(registerForRemote: registerForRemote, tokenTimeout: tokenTimeout)
        // iOS suspends the app soon after this returns.
        await waitForUnregisters()
    }

    private func refreshRegistration(registerForRemote: @MainActor () -> Void, tokenTimeout: Duration) async {
        if await retryIfDue() {
            await waitUntilIdle()
            return
        }
        guard isRegistrationStale else { return }
        guard token == nil else {
            await sync(force: true)
            await waitUntilIdle()
            return
        }
        registerForRemote()
        let sleep = self.sleep
        let timer = Task { [weak self] in
            try? await sleep(tokenTimeout)
            self?.resumeTokenWaiters()
        }
        await withCheckedContinuation { tokenWaiters.append($0) }
        timer.cancel()
        await waitUntilIdle()
    }

    private func resumeTokenWaiters() {
        let waiters = tokenWaiters
        tokenWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Sends again once an `over_capacity` wait is over (#37), or when the last
    /// send failed (#102, X-fb25c491d4), so the reader doesn't have to
    /// relaunch, and a relay that missed a topic's removal doesn't keep
    /// pushing it. Called when the app comes to the front and from background
    /// refresh, the moments the app is running anyway: no timer is kept for a
    /// reset hours away. True if it sent.
    /// An old relay's `DELETE` that's due goes too (#85), but doesn't count as
    /// having sent, so background refresh still checks the registration.
    @discardableResult
    func retryIfDue() async -> Bool {
        guard token != nil else { return false }
        startUnregisters()
        if let wait = capacityWait {
            guard now() >= wait.date else { return false }
            capacityWait = nil
            await sync(force: true)
            return true
        }
        guard isSendOwed else { return false }
        await sync(force: false)
        return true
    }

    func didFailToRegister(_ description: String) {
        status = .failed("APNs registration failed: \(description)")
    }

    /// After any store change. Sends only if the set of hashes moved.
    func storeDidChange() async {
        await sync(force: false)
    }

    /// The relay URL setting changed. The new relay gets the full set, and the
    /// old one is told to forget this device, so it stops pushing to a token
    /// the reader moved away from.
    ///
    /// The `DELETE` is queued, not sent here (#85, X-068b3e2c25,
    /// X-8b8de2daa5). Sent from here, a failure was dropped, and it could land
    /// while a pass to the old relay was waiting to retry its `PUT`, which then
    /// registered the device there again. In the queue it's saved until a 2xx,
    /// and it never overlaps a `PUT` to the same relay.
    ///
    /// The old relay's `Retry-After` says nothing about the new one, so a wait
    /// for it ends here (#102, X-f1919b4614).
    func relayURLDidChange(from oldURL: URL) async {
        if oldURL != relayURL() { queueUnregister(oldURL) }
        accepted = nil
        retryWait?.cancel()
        await sync(force: true)
    }

    // MARK: - Push health check (#13)

    /// Registers one more hash next to the subscriptions' and waits for the
    /// relay to accept it. False when there's no token or the relay refused.
    /// Returns when cancelled, which the check's deadline relies on.
    func addTemporaryHash(_ hash: String) async -> Bool {
        guard token != nil else { return false }
        if !temporaryHashes.contains(hash) { temporaryHashes.append(hash) }
        await sync(force: false)
        // A send already under way picks the hash up in one more pass, after
        // which `accepted` has it.
        await waitUntilIdle()
        return accepted?.hashes.contains(hash) == true
    }

    /// Takes a temporary hash back out. Not awaited by the check: the relay
    /// forgets it on the next registration anyway.
    func removeTemporaryHash(_ hash: String) async {
        guard temporaryHashes.contains(hash) else { return }
        temporaryHashes.removeAll { $0 == hash }
        await sync(force: false)
    }

    // MARK: - Sending

    /// Returns early if the caller is cancelled. The send carries on.
    private func waitUntilIdle() async {
        guard isSending else { return }
        let (idle, continuation) = AsyncStream<Void>.makeStream()
        idleWaiters.append(continuation)
        // Nothing is ever yielded: it ends when the send does, or on
        // cancellation.
        for await _ in idle {}
    }

    /// Starts a send and waits for it, or, with one under way, asks for one
    /// more pass and returns at once.
    func sync(force: Bool) async {
        if force { forceNextPass = true }
        guard !isSending else {
            needsAnotherPass = true
            return
        }
        isSending = true
        Task { await runPasses() }
        await waitUntilIdle()
    }

    private func runPasses() async {
        repeat {
            needsAnotherPass = false
            let forced = forceNextPass
            forceNextPass = false
            await pass(force: forced)
        } while needsAnotherPass
        isSending = false
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.finish() }
    }

    /// The relay in use first, then the old ones, so that an old relay can't
    /// delay the new one's registration (#102, X-f1919b4614).
    private func pass(force: Bool) async {
        guard let token else {
            status = .waitingForToken
            return
        }
        let url = relayURL()
        registeringURL = url
        await register(token: token, with: url, force: force)
        registeringURL = nil
        // After a move, the next pass registers with the new relay first.
        if relayURL() == url { startUnregisters() }
    }

    private func register(token: String, with url: URL, force: Bool) async {
        guard let servers = try? await subscriptions.servers(),
              let stored = try? await subscriptions.subscriptions() else { return }
        // The check's hash goes first, so the 200-hash cut can't drop it.
        let subscribed = RelayTargets(servers: servers, subscriptions: stored).hashes
        let hashes = Array((temporaryHashes + subscribed.filter { !temporaryHashes.contains($0) })
            .prefix(RelayTargets.maxHashes))
        if !force, !isSendOwed, let accepted,
           accepted.token == token, accepted.url == url, accepted.hashes == hashes {
            return
        }
        // Waiting out the relay's budget. A move to another relay still sends.
        if let wait = capacityWait, wait.url == url, now() < wait.date {
            status = .atCapacity(stillRegistered: hasLiveRegistration(token: token, hashes: hashes), retryAt: wait.date)
            return
        }
        capacityWait = nil

        let registration = RelayRegistration(
            token: token,
            platform: .current,
            env: .current,
            hashes: hashes
        )
        status = .registering
        // Moved back to a relay while its `DELETE` was on the way: landing
        // second, that would unregister the relay in use (#85).
        if let deleting, deleting.url == url { _ = await deleting.request.value }
        let client = makeClient(url)
        var attempt = 0
        while true {
            // The reader moved to another relay while this pass waited to
            // retry (#85, X-8b8de2daa5). Sending anyway would register the
            // device again with the relay about to be told to forget it.
            // `relayURLDidChange` has already asked for the pass that follows.
            guard relayURL() == url else { return }
            // Before the answer, which may be lost after the relay applied it.
            rememberSent(token, to: url)
            do {
                try await client.register(registration)
                // The move came while the `PUT` was on its way, so the old
                // relay holds the device again. Its `DELETE` was held back
                // while this ran, and follows the next pass.
                guard relayURL() == url else {
                    needsAnotherPass = true
                    return
                }
                accepted = (token, url, hashes)
                isSendOwed = false
                // Only the token just accepted: an earlier one died when
                // APNs replaced it.
                setSentTokens(SentTokens(url: url, tokens: [token]))
                storage?.setDouble(now().timeIntervalSince1970, forKey: Self.lastRegisteredKey)
                status = .registered(topicCount: hashes.count - temporaryHashes.count)
                return
            } catch {
                if case .overCapacity(let retryAfter) = error {
                    let retryAt = Self.capacityRetryDate(retryAfter: retryAfter, now: now())
                    capacityWait = (url, retryAt)
                    status = .atCapacity(stillRegistered: hasLiveRegistration(token: token, hashes: hashes), retryAt: retryAt)
                    return
                }
                // Not for a `4xx`: the relay calls it a bug, and it would
                // answer the same each time the app came to the front.
                if error.isRetryable { isSendOwed = true }
                guard error.isRetryable, attempt < Self.retryDelays.count else {
                    status = .failed(Self.describe(error))
                    return
                }
                var delay = Self.retryDelays[attempt]
                if case .rateLimited(let retryAfter) = error {
                    delay = Self.rateLimitDelay(retryAfter: retryAfter, atLeast: delay)
                }
                attempt += 1
                // The old relays had their turn after this one's, and needn't
                // sit out its retries.
                if relayURL() == url { startUnregisters() }
                await waitToRetry(delay)
            }
        }
    }

    /// Ends early when the reader moves to another relay.
    private func waitToRetry(_ delay: Duration) async {
        let sleep = self.sleep
        let wait = Task { _ = try? await sleep(delay) }
        retryWait = wait
        await wait.value
        retryWait = nil
    }

    /// Whether the relay should still hold a registration that covers what
    /// would be sent: one accepted this session for the same token with no
    /// topic the relay hasn't seen, or, before any this session, one accepted
    /// inside the relay's expiry. The stored time isn't tied to a token or
    /// hashes, so a fresh token after a reinstall can read as registered; the
    /// retry after the wait registers it either way.
    private func hasLiveRegistration(token: String, hashes: [String]) -> Bool {
        if let accepted {
            return accepted.token == token && Set(hashes).isSubset(of: accepted.hashes)
        }
        guard let last = storage?.double(forKey: Self.lastRegisteredKey) else { return false }
        return now().timeIntervalSince1970 - last < Self.relayExpiry
    }

    // MARK: - Old relays (#85)

    /// The tokens one relay has been sent in a `PUT`, accepted or not.
    struct SentTokens: Codable, Equatable {
        let url: URL
        var tokens: [String]

        static func load(from storage: (any SettingsStoring)?) -> SentTokens? {
            storage?.string(forKey: PushRegistrar.sentTokensKey)
                .flatMap { try? JSONDecoder().decode(SentTokens.self, from: Data($0.utf8)) }
        }
    }

    private func rememberSent(_ token: String, to url: URL) {
        // `relayURLDidChange` has normally queued and cleared another
        // relay's. This keeps one that got its `PUT` as the URL moved.
        if let sentTokens, sentTokens.url != url { queueUnregister(sentTokens.url) }
        var sent = sentTokens ?? SentTokens(url: url, tokens: [])
        guard !sent.tokens.contains(token) else { return }
        sent.tokens = (sent.tokens + [token]).suffix(Self.maxSentTokens)
        setSentTokens(sent)
    }

    private func setSentTokens(_ sent: SentTokens?) {
        guard sent != sentTokens else { return }
        sentTokens = sent
        let data = sent.flatMap { try? JSONEncoder().encode($0) }
        storage?.setString(data.map { String(decoding: $0, as: UTF8.self) }, forKey: Self.sentTokensKey)
    }

    /// A relay the reader moved away from, a token it was sent, and when the
    /// reader left.
    struct PendingUnregister: Codable, Equatable {
        let url: URL
        /// Never the current token unless the relay was given that one (#102,
        /// F-2e741c7bba).
        let token: String
        let since: Date

        /// Reads the queue back. A value that doesn't decode is dropped: it's
        /// the app's own, and an old relay forgets the device in 60 days
        /// anyway. So is a queue from before #102, which didn't say which
        /// token to send.
        static func load(from storage: (any SettingsStoring)?) -> [PendingUnregister] {
            guard let text = storage?.string(forKey: PushRegistrar.pendingUnregistersKey),
                  let entries = try? JSONDecoder().decode([PendingUnregister].self, from: Data(text.utf8))
            else { return [] }
            return Array(entries.suffix(PushRegistrar.maxPendingUnregisters))
        }
    }

    /// Remembers that `url` should forget the tokens it was sent. A relay that
    /// was never sent one gets no `DELETE`. Moving back to a relay takes it
    /// off the list: a `DELETE` there now would unregister the relay in use.
    private func queueUnregister(_ url: URL) {
        let current = relayURL()
        pendingUnregisters.removeAll { $0.url == current }
        if url != current, let sent = sentTokens, sent.url == url {
            pendingUnregisters.removeAll { $0.url == url && sent.tokens.contains($0.token) }
            pendingUnregisters += sent.tokens.map { PendingUnregister(url: url, token: $0, since: now()) }
            setSentTokens(nil)
            unregisterNotBefore[url] = nil
        }
        pendingUnregisters = Array(pendingUnregisters.suffix(Self.maxPendingUnregisters))
        savePendingUnregisters()
    }

    private func savePendingUnregisters() {
        guard let storage else { return }
        guard !pendingUnregisters.isEmpty,
              let data = try? JSONEncoder().encode(pendingUnregisters)
        else {
            storage.setString(nil, forKey: Self.pendingUnregistersKey)
            return
        }
        storage.setString(String(decoding: data, as: UTF8.self), forKey: Self.pendingUnregistersKey)
    }

    private func isUnregisterDue(_ url: URL) -> Bool {
        unregisterNotBefore[url].map { now() >= $0 } ?? true
    }

    /// Sends the old relays' `DELETE`s that are due, one after another in a
    /// task nothing here waits for: each may take 30 s.
    private func startUnregisters() {
        guard unregistering == nil, nextUnregister() != nil else { return }
        unregistering = Task {
            while let entry = nextUnregister() { await sendUnregister(entry) }
            unregistering = nil
        }
    }

    /// Returns early if the caller is cancelled. The `DELETE`s carry on.
    func waitForUnregisters() async {
        guard let unregistering else { return }
        await waitUnlessCancelled(for: unregistering)
    }

    /// The oldest `DELETE` that can go now. Drops any for the relay in use,
    /// and any past the relay's 60-day expiry, since that relay has forgotten
    /// the device by itself.
    private func nextUnregister() -> PendingUnregister? {
        let current = relayURL()
        let before = pendingUnregisters.count
        pendingUnregisters.removeAll { $0.url == current || now().timeIntervalSince($0.since) > Self.relayExpiry }
        if pendingUnregisters.count != before { savePendingUnregisters() }
        return pendingUnregisters.first { $0.url != registeringURL && isUnregisterDue($0.url) }
    }

    /// Keeps an entry whose `DELETE` doesn't get a 2xx for a later pass,
    /// launch or return to the front. A relay that calls the request a bug
    /// (another `4xx`) won't take it later either, so that one is dropped.
    private func sendUnregister(_ entry: PendingUnregister) async {
        let client = makeClient(entry.url)
        let request = Task { () -> RelayError? in
            do throws(RelayError) {
                try await client.unregister(token: entry.token)
                return nil
            } catch {
                return error
            }
        }
        deleting = (entry.url, request)
        let error = await request.value
        deleting = nil
        // Always in the future, even after a `Retry-After: 0`, or
        // `startUnregisters` would send it again at once, without end.
        let retryAt = now().addingTimeInterval(Self.unregisterRetryDelay)
        switch error {
        case .overCapacity(let retryAfter):
            unregisterNotBefore[entry.url] = max(retryAt, Self.capacityRetryDate(retryAfter: retryAfter, now: now()))
        case .rateLimited, .unavailable, .transport:
            unregisterNotBefore[entry.url] = retryAt
        case nil, .rejected, .invalidRelayURL:
            pendingUnregisters.removeAll { $0 == entry }
            savePendingUnregisters()
        }
    }

    /// The wait after a `429`: `Retry-After` capped at five minutes, and never
    /// shorter than the usual retry delay. `RelayClient.retryAfter` already
    /// drops a NaN or negative header, but this is where the value becomes a
    /// `Duration`, and `Duration.seconds` traps on NaN or on a value past its
    /// range, so it's checked here too rather than trusted (#46). `min` alone
    /// wasn't enough: `min(.nan, 300)` is NaN.
    static func rateLimitDelay(retryAfter: TimeInterval?, atLeast delay: Duration) -> Duration {
        guard let seconds = retryAfter?.finiteClamped(to: 0...300), seconds > 0 else { return delay }
        // network-rule: `finiteClamped` above leaves a finite value in 0...300.
        return max(delay, .seconds(seconds))
    }

    /// `Retry-After` from now, capped at a day. Without one, the relay's next
    /// reset, 00:00 UTC.
    static func capacityRetryDate(retryAfter: TimeInterval?, now: Date) -> Date {
        if let retryAfter, retryAfter >= 0 {
            return now.addingTimeInterval(min(retryAfter, maxCapacityWait))
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        return utc.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime)
            ?? now.addingTimeInterval(maxCapacityWait)
    }

    /// The reset in the reader's own time zone, not as "midnight UTC". It can
    /// fall on the reader's next day, so that's said.
    static func capacityMessage(stillRegistered: Bool, retryAt: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = retryAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
        let when = calendar.isDate(retryAt, inSameDayAs: now) ? "after \(time)" : "tomorrow after \(time)"
        return stillRegistered
            ? "The relay is at capacity today. Notifications keep working, and Pondping will try again \(when)."
            : "The relay is at capacity today, so new topics won't get notifications yet. Pondping will try again \(when)."
    }

    static func describe(_ error: RelayError) -> String {
        switch error {
        case .rateLimited: "The relay is busy. Pondping will try again."
        case .overCapacity(let retryAfter):
            capacityMessage(stillRegistered: false, retryAt: capacityRetryDate(retryAfter: retryAfter, now: .now), now: .now)
        case .unavailable(let status): "The relay answered \(status)."
        case .rejected(let status, let code): "The relay refused the registration (\(status)\(code.map { ", \($0)" } ?? ""))."
        case .transport(let description): description
        case .invalidRelayURL: "The relay URL isn't valid."
        }
    }
}
