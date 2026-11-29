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
/// the relay asks. Any other `4xx` is a bug and shows in Settings.
@MainActor
@Observable
final class PushRegistrar {

    enum Status: Equatable {
        /// No APNs token yet: notifications not allowed, still registering
        /// with APNs, or a test run.
        case waitingForToken
        case registering
        case registered(topicCount: Int)
        case failed(String)
    }

    private(set) var status: Status = .waitingForToken
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    /// The token in hex, once APNs has given one.
    private(set) var token: String?

    private let subscriptions: any SubscriptionStore
    private let relayURL: @MainActor () -> URL
    private let makeClient: @MainActor (URL) -> RelayClient
    private let sleep: @Sendable (Duration) async throws -> Void

    /// What the relay last accepted, so an unchanged set isn't sent again.
    private var accepted: (token: String, url: URL, hashes: [String])?
    private var isSending = false
    private var needsAnotherPass = false
    private var forceNextPass = false

    /// Delays between attempts after a retryable failure.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120)]

    init(
        subscriptions: any SubscriptionStore,
        relayURL: @escaping @MainActor () -> URL,
        makeClient: @escaping @MainActor (URL) -> RelayClient = { RelayClient(baseURL: $0) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.subscriptions = subscriptions
        self.relayURL = relayURL
        self.makeClient = makeClient
        self.sleep = sleep
    }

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

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    // MARK: - Events

    /// From the app delegate. Always sends: a new token has no registration.
    func didRegister(deviceToken: Data) async {
        token = deviceToken.hexString
        await sync(force: true)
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

    // MARK: - Sending

    func sync(force: Bool) async {
        if force { forceNextPass = true }
        guard !isSending else {
            needsAnotherPass = true
            return
        }
        isSending = true
        defer { isSending = false }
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
        let hashes = RelayTargets(servers: servers, subscriptions: stored).hashes
        let url = relayURL()
        if !force, let accepted, accepted.token == token, accepted.url == url, accepted.hashes == hashes {
            return
        }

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
                status = .registered(topicCount: hashes.count)
                return
            } catch {
                guard error.isRetryable, attempt < Self.retryDelays.count else {
                    status = .failed(Self.describe(error))
                    return
                }
                var delay = Self.retryDelays[attempt]
                if case .rateLimited(let retryAfter?) = error {
                    delay = max(delay, .seconds(min(retryAfter, 300)))
                }
                attempt += 1
                do { try await sleep(delay) } catch { return }
            }
        }
    }

    static func describe(_ error: RelayError) -> String {
        switch error {
        case .rateLimited: "The relay is busy. Pondping will try again."
        case .unavailable(let status): "The relay answered \(status)."
        case .rejected(let status, let code): "The relay refused the registration (\(status)\(code.map { ", \($0)" } ?? ""))."
        case .transport(let description): description
        case .invalidRelayURL: "The relay URL isn't valid."
        }
    }
}
