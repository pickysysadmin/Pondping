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
/// What each relay may hold is saved in `RelayRecords` (#125), and everything
/// here works from the difference between a record and what's wanted: the relay
/// in use gets a `PUT`, and every other one a `DELETE` until it holds nothing.
/// What's kept in memory is only about the requests this process is making.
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

    /// Set for a launch whose store didn't open (#127, X-2a73824d0e): its
    /// empty stand-in's topics, sent as a `PUT`, would replace the real ones
    /// at the relay. An old relay's `DELETE` still goes, since that comes from
    /// the saved records.
    @ObservationIgnored var leavesRegistrationAlone = false
    static let storeUnavailableMessage
        = "Pondping couldn't open its message store, so it's leaving the relay registration as it was."

    private let subscriptions: any SubscriptionStore
    private let relayURL: @MainActor () -> URL
    private let makeClient: @MainActor (URL) -> RelayClient
    private let sleep: @Sendable (Duration) async throws -> Void
    /// What each relay may hold, saved (#125).
    private let records: RelayRecords
    private let now: () -> Date
    private var tokenWaiters: [CheckedContinuation<Void, Never>] = []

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
    /// The wait before a retry, for a move to another relay to end early.
    private var retryWait: Task<Void, Never>?
    /// The relay the current pass is registering with, which must get no
    /// `DELETE` meanwhile: arriving in the wrong order, it would undo the
    /// `PUT`, or be undone by it (#85).
    private var registeringURL: URL?
    /// Works through the old relays' `DELETE`s, beside registrations.
    private var unregistering: Task<Void, Never>?
    /// The `DELETE` on its way, for a `PUT` to the same relay to wait for. It
    /// ends once the record is updated too. Otherwise the `PUT` could go first,
    /// and the late update would take out the token it had just sent.
    private var deleting: (url: URL, request: Task<Void, Never>)?

    /// Delays between attempts after a retryable failure.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120)]

    /// `storage` is where the records are saved, nil in tests that don't care.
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
        self.now = now
        self.records = RelayRecords(storage: storage, current: relayURL(), now: now())
    }

    /// More than one only while a new token's `PUT` hasn't been accepted.
    nonisolated static let maxSentTokens = 4
    /// The most old relays remembered. A reader moving between more relays
    /// than this before any of them answers is unlikely, and the oldest is
    /// the one closest to forgetting the device on its own.
    nonisolated static let maxOldRelays = 8
    /// How long a failed `DELETE` waits before it's sent again: a store change
    /// runs a pass, and a dead relay shouldn't get a request per message.
    nonisolated static let unregisterRetryDelay: TimeInterval = 15 * 60
    /// Well inside the relay's 60-day expiry, and rare enough that background
    /// refreshes don't spend the shared relay's request budget (#20).
    nonisolated static let staleAfter: TimeInterval = 7 * 24 * 60 * 60
    /// The relay forgets a token it hasn't heard from in this long.
    nonisolated static let relayExpiry: TimeInterval = 60 * 24 * 60 * 60
    /// The relay's budget resets daily, so a longer `Retry-After` is a bug,
    /// and following it would leave the device unregistered for days.
    nonisolated static let maxCapacityWait: TimeInterval = 24 * 60 * 60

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
    /// The first token of a launch also ends the waits an earlier process
    /// saved, so a launch tries every relay at once, at a request each.
    func didRegister(deviceToken: Data) async {
        if token == nil { records.endWaits() }
        token = deviceToken.hexString
        resumeTokenWaiters()
        await sync(force: true)
    }

    // MARK: - Background refresh (#13)

    /// True when the relay in use hasn't accepted a registration from this
    /// device in `staleAfter`, or never has.
    var isRegistrationStale: Bool {
        records[relayURL()]?.isStale(at: now()) ?? true
    }

    /// Resets the relay's 60-day expiry for a device whose app is seldom
    /// opened, and sends what an earlier process couldn't. A background launch
    /// has no token until it asks APNs, so it asks and waits a few seconds; the
    /// token's arrival sends the registration.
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
        guard token == nil else {
            guard isRegistrationStale else { return }
            await sync(force: true)
            await waitUntilIdle()
            return
        }
        guard await needsRegistration() else { return }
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

    /// Before this launch has a token: whether the relay in use may hold
    /// something other than what's wanted (#125, X-cc14b005d3). A background
    /// launch opens no window, so nothing else sends. The topics are compared
    /// too, in case the process ended before a change was sent at all. Not
    /// while the relay is at capacity (#37).
    private func needsRegistration() async -> Bool {
        guard !leavesRegistrationAlone else { return false }
        guard let record = records[relayURL()] else { return true }
        guard !record.isWaiting(at: now()) else { return false }
        guard !record.isSendOwed, !record.isStale(at: now()), let held = record.accepted?.hashes else { return true }
        guard let wanted = await wantedHashes() else { return false }
        return held != wanted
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
    /// having sent, so background refresh still checks the registration. It
    /// names a saved token, so once the relay in use is settled it doesn't wait
    /// for this launch's.
    @discardableResult
    func retryIfDue() async -> Bool {
        let record = records[relayURL()]
        guard token != nil else {
            if record?.isSettled == true { startUnregisters() }
            return false
        }
        startUnregisters()
        guard let record, record.isSendOwed, !record.isWaiting(at: now()) else { return false }
        await sync(force: true)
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
    /// The `DELETE` isn't sent here (#85, X-068b3e2c25, X-8b8de2daa5). Sent
    /// from here, a failure was dropped, and it could land while a pass to the
    /// old relay was waiting to retry its `PUT`, which then registered the
    /// device there again. The old relay's record stays until a 2xx, and its
    /// `DELETE` never overlaps a `PUT` to the same relay.
    ///
    /// The old relay's `Retry-After` says nothing about the new one, so a wait
    /// for it ends here (#102, X-f1919b4614).
    func relayURLDidChange() async {
        records.settle(current: relayURL(), now: now())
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
        // which the record has it.
        await waitUntilIdle()
        return records[relayURL()]?.accepted?.hashes?.contains(hash) == true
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
        records.settle(current: url, now: now())
        registeringURL = url
        await register(token: token, with: url, force: force)
        registeringURL = nil
        // After a move, the next pass registers with the new relay first.
        if relayURL() == url { startUnregisters() }
    }

    /// The topics the relay in use should hold, or nil if the store can't be
    /// read.
    private func wantedHashes() async -> [String]? {
        guard let servers = try? await subscriptions.servers(),
              let stored = try? await subscriptions.subscriptions() else { return nil }
        // The check's hash goes first, so the 200-hash cut can't drop it.
        let subscribed = RelayTargets(servers: servers, subscriptions: stored).hashes
        return Array((temporaryHashes + subscribed.filter { !temporaryHashes.contains($0) })
            .prefix(RelayTargets.maxHashes))
    }

    private func register(token: String, with url: URL, force: Bool) async {
        guard !leavesRegistrationAlone else {
            status = .failed(Self.storeUnavailableMessage)
            return
        }
        guard let hashes = await wantedHashes() else { return }
        if let record = records[url] {
            if !force, !record.isSendOwed, let accepted = record.accepted,
               accepted.token == token, accepted.hashes == hashes {
                return
            }
            // Waiting out the relay's budget. A move to another relay still sends.
            if let notBefore = record.notBefore, record.isWaiting(at: now()) {
                status = .atCapacity(stillRegistered: isCovered(token: token, hashes: hashes, by: url), retryAt: notBefore)
                return
            }
        }

        let registration = RelayRegistration(
            token: token,
            platform: .current,
            env: .current,
            hashes: hashes
        )
        status = .registering
        // Moved back to a relay while its `DELETE` was on the way: landing
        // second, that would unregister the relay in use (#85).
        if let deleting, deleting.url.isSameRelay(as: url) { await deleting.request.value }
        let client = makeClient(url)
        var attempt = 0
        while true {
            // The reader moved to another relay while this pass waited to
            // retry (#85, X-8b8de2daa5). Sending anyway would register the
            // device again with the relay about to be told to forget it.
            // The next pass registers with that one.
            guard relayURL() == url else {
                needsAnotherPass = true
                return
            }
            let wasOwed = records[url]?.isSendOwed == true
            // Before the answer, which may be lost after the relay applied it.
            records.willRegister(token, with: url)
            do {
                try await client.register(registration)
                // The move came while the `PUT` was on its way, so the old
                // relay holds the device again. Its `DELETE` was held back
                // while this ran, and follows the next pass.
                guard relayURL() == url else {
                    needsAnotherPass = true
                    return
                }
                records.didRegister(token, hashes: hashes, with: url, now: now())
                status = .registered(topicCount: hashes.count - temporaryHashes.count)
                return
            } catch {
                // The same for a refusal, whatever it is. Sleeping first held
                // the new relay's registration, and this one's `DELETE`, for as
                // long as this relay's `Retry-After` said (#125,
                // F-f564a2a9a6).
                guard relayURL() == url else {
                    needsAnotherPass = true
                    return
                }
                if case .overCapacity(let retryAfter) = error {
                    let retryAt = Self.capacityRetryDate(retryAfter: retryAfter, now: now())
                    records.wait(for: url, until: retryAt)
                    status = .atCapacity(stillRegistered: isCovered(token: token, hashes: hashes, by: url), retryAt: retryAt)
                    return
                }
                if !error.isRetryable { records.didRefuse(by: url, afterUnansweredSend: wasOwed) }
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
                startUnregisters()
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

    private func isCovered(token: String, hashes: [String], by url: URL) -> Bool {
        records[url]?.covers(token: token, hashes: hashes, at: now()) == true
    }

    // MARK: - Old relays (#85)

    /// Sends the old relays' `DELETE`s that are due, one after another in a
    /// task nothing here waits for: each may take 30 s.
    private func startUnregisters() {
        guard unregistering == nil, nextUnregister() != nil else { return }
        unregistering = Task {
            while let next = nextUnregister() { await sendUnregister(next.token, to: next.url) }
            unregistering = nil
        }
    }

    /// Returns early if the caller is cancelled. The `DELETE`s carry on.
    func waitForUnregisters() async {
        guard let unregistering else { return }
        await waitUnlessCancelled(for: unregistering)
    }

    /// The oldest `DELETE` that can go now. None to a relay past its 60-day
    /// expiry, since it has forgotten the device by itself.
    private func nextUnregister() -> (url: URL, token: String)? {
        let now = now()
        records.settle(current: relayURL(), now: now)
        for record in records.all where record.leftAt != nil && !record.isExpired(at: now) {
            guard !record.url.isSameRelay(as: registeringURL), !record.isWaiting(at: now), let token = record.tokens.first else { continue }
            return (record.url, token)
        }
        return nil
    }

    /// Keeps a token whose `DELETE` doesn't get a 2xx for a later pass, launch
    /// or return to the front. A relay that calls the request a bug (another
    /// `4xx`) won't take it later either, so that one is dropped.
    private func sendUnregister(_ token: String, to url: URL) async {
        let client = makeClient(url)
        let request = Task {
            do throws(RelayError) {
                try await client.unregister(token: token)
                records.didUnregister(token, from: url)
            } catch {
                unregisterFailed(error, token: token, from: url)
            }
        }
        deleting = (url, request)
        await request.value
        deleting = nil
    }

    private func unregisterFailed(_ error: RelayError, token: String, from url: URL) {
        // Always in the future, even after a `Retry-After: 0`, or
        // `startUnregisters` would send it again at once, without end.
        var retryAt = now().addingTimeInterval(Self.unregisterRetryDelay)
        switch error {
        case .overCapacity(let retryAfter):
            retryAt = max(retryAt, Self.capacityRetryDate(retryAfter: retryAfter, now: now()))
        case .rateLimited, .unavailable, .transport:
            break
        case .rejected, .invalidRelayURL:
            records.didUnregister(token, from: url)
            return
        }
        // Moved back to meanwhile, the relay is about to get a `PUT`, which
        // this must not hold up.
        if records[url]?.leftAt != nil { records.wait(for: url, until: retryAt) }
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
