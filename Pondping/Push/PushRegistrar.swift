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
/// Sends are serialised: one at a time, and a change during a send is picked
/// up by one more pass after it. `429` and `5xx` are retried with backoff, as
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
    /// finish.
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var needsAnotherPass = false
    private var forceNextPass = false
    /// Set by `503 over_capacity` (#37): no send to `url` before `date`, since
    /// the relay would refuse it and the refusal still costs it a request.
    /// In memory only, because a relaunch sends anyway, and costs one request.
    private var capacityWait: (url: URL, date: Date)?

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
    }

    static let lastRegisteredKey = "ca.pickysysadmin.Pondping.push.lastRegisteredAt"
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
        if await retryIfDue() { return }
        guard isRegistrationStale else { return }
        guard token == nil else {
            await sync(force: true)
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

    /// Sends again once an `over_capacity` wait is over (#37), so the reader
    /// doesn't have to relaunch. Called when the app comes to the front and
    /// from background refresh, the moments the app is running anyway: no
    /// timer is kept for a reset hours away. True if it sent.
    @discardableResult
    func retryIfDue() async -> Bool {
        guard let wait = capacityWait, now() >= wait.date else { return false }
        capacityWait = nil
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

    /// The relay URL setting changed. The old relay is told to forget this
    /// device first, so it stops pushing to a token the reader moved away
    /// from, then the new one gets the full set.
    func relayURLDidChange(from oldURL: URL) async {
        if let token, oldURL != relayURL() {
            try? await makeClient(oldURL).unregister(token: token)
        }
        accepted = nil
        await sync(force: true)
    }

    // MARK: - Push health check (#13)

    /// Registers one more hash next to the subscriptions' and waits for the
    /// relay to accept it. False when there's no token or the relay refused.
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

    private func waitUntilIdle() async {
        guard isSending else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    func sync(force: Bool) async {
        if force { forceNextPass = true }
        guard !isSending else {
            needsAnotherPass = true
            return
        }
        isSending = true
        defer {
            isSending = false
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        repeat {
            needsAnotherPass = false
            let forced = forceNextPass
            forceNextPass = false
            await pass(force: forced)
        } while needsAnotherPass
    }

    private func pass(force: Bool) async {
        guard let token else {
            status = .waitingForToken
            return
        }
        guard let servers = try? await subscriptions.servers(),
              let stored = try? await subscriptions.subscriptions() else { return }
        // The check's hash goes first, so the 200-hash cut can't drop it.
        let subscribed = RelayTargets(servers: servers, subscriptions: stored).hashes
        let hashes = Array((temporaryHashes + subscribed.filter { !temporaryHashes.contains($0) })
            .prefix(RelayTargets.maxHashes))
        let url = relayURL()
        if !force, let accepted, accepted.token == token, accepted.url == url, accepted.hashes == hashes {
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
        let client = makeClient(url)
        var attempt = 0
        while true {
            do {
                try await client.register(registration)
                accepted = (token, url, hashes)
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
                guard error.isRetryable, attempt < Self.retryDelays.count else {
                    status = .failed(Self.describe(error))
                    return
                }
                var delay = Self.retryDelays[attempt]
                if case .rateLimited(let retryAfter) = error {
                    delay = Self.rateLimitDelay(retryAfter: retryAfter, atLeast: delay)
                }
                attempt += 1
                do { try await sleep(delay) } catch { return }
            }
        }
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
