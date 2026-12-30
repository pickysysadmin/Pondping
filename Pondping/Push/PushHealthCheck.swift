//
//  PushHealthCheck.swift
//  Pondping
//

import Foundation
import Observation

/// Tells a reader whether their server is wired to the relay (#13).
///
/// ntfy never reports its `upstream-base-url`, and a wrong `base-url` makes
/// pushes silently go nowhere (`server-setup.md`), so the only real test is
/// end to end. The check:
///
/// 1. makes up a throwaway topic, `pondping-check-<random>`, and registers its
///    hash with the relay for this device, next to the subscriptions';
/// 2. publishes one message to it on the reader's server, with the server's
///    saved sign-in;
/// 3. waits for the relay's push to come back, which proves ntfy forwarded
///    the poll request, the hashes agree, and APNs reached the device;
/// 4. takes the hash back out of the registration.
///
/// The throwaway topic keeps the check out of the reader's feeds and anyone
/// else's devices. A server that denies writes to new topics answers 403,
/// which is reported as such, not as "not configured". Nothing new leaves the
/// device: the server gets one message from its own user, and the relay a
/// random topic's hash, as for any subscription.
///
/// The push is noticed by `NotificationRouter` while the app is in front, or
/// by the extension (through `ExtensionPreferences`) if the phone is locked
/// mid-check.
@MainActor
@Observable
final class PushHealthCheck {

    nonisolated enum Outcome: String, Codable, Sendable {
        case working
        case notConfigured
        /// The server refused to let this account publish to a new topic.
        case publishRefused
        /// The account has to accept the server's terms first (#145).
        case termsNotAccepted
        case publishFailed
        case relayFailed
        case notificationsOff
        /// No APNs token yet, which is also every simulator run without a
        /// network.
        case noToken
        /// ntfy.sh, which only wakes the official app (#20).
        case unsupported
    }

    nonisolated struct Result: Codable, Equatable, Sendable {
        let outcome: Outcome
        let checkedAt: Date
        /// The error behind `publishFailed` or `relayFailed`.
        var detail: String?
    }

    /// Dependencies, as closures so tests can script each step.
    struct Steps {
        var isAuthorized: @MainActor () async -> Bool
        var hasToken: @MainActor () -> Bool
        var register: @MainActor (String) async -> Bool
        var unregister: @MainActor (String) async -> Void
        /// The relay's error, for `relayFailed`.
        var relayProblem: @MainActor () -> String?
        var publish: @Sendable (ServerSnapshot, String) async throws -> Void
    }

    /// How long to wait for the push. The relay and APNs usually take a second
    /// or two; this leaves room for a slow server or a phone on a weak signal.
    static let defaultTimeout: Duration = .seconds(25)

    /// The longest registering with the relay or publishing to the server may
    /// take (#81, X-910520f363). There is one check at a time for the whole
    /// app, so a server that trickled its answer to the publish kept every
    /// other server's check refused ("A check is already running") until
    /// relaunch. `boundedData` has a deadline of its own; this one holds
    /// whatever `steps` does.
    static let defaultStepDeadline: Duration = .seconds(30)
    nonisolated static let topicPrefix = "pondping-check-"
    static let resultsKey = "ca.pickysysadmin.Pondping.push.checkResults"

    /// The server a check is running for.
    private(set) var runningServerID: UUID?
    /// The last check that reached a verdict, per server. Kept across launches
    /// for Settings' "Instant push" line.
    private(set) var results: [UUID: Result]

    private let steps: Steps
    private let storage: any SettingsStoring
    private let extensionPreferences: ExtensionPreferences?
    /// The publish runs in the server's lane (#114): the check waits for the
    /// relay after loading the server, and the reader can remove it meanwhile.
    private let lanes: ServerLanes
    private let timeout: Duration
    private let stepDeadline: Duration
    private let now: () -> Date
    private let makeTopic: () -> String

    private var pendingHash: String?
    private var didArrive = false
    private var arrival: CheckedContinuation<Bool, Never>?

    init(
        steps: Steps,
        storage: any SettingsStoring,
        extensionPreferences: ExtensionPreferences?,
        lanes: ServerLanes = ServerLanes(),
        timeout: Duration = PushHealthCheck.defaultTimeout,
        stepDeadline: Duration = PushHealthCheck.defaultStepDeadline,
        now: @escaping () -> Date = Date.init,
        makeTopic: @escaping () -> String = PushHealthCheck.randomTopic
    ) {
        self.steps = steps
        self.storage = storage
        self.extensionPreferences = extensionPreferences
        self.lanes = lanes
        self.timeout = timeout
        self.stepDeadline = stepDeadline
        self.now = now
        self.makeTopic = makeTopic
        self.results = Self.loadResults(from: storage)
    }

    nonisolated static func randomTopic() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return topicPrefix + String((0..<20).map { _ in alphabet.randomElement()! })
    }

    // MARK: - Running

    @discardableResult
    func run(server: ServerSnapshot) async -> Result {
        guard runningServerID == nil else {
            return Result(outcome: .publishFailed, checkedAt: now(), detail: "A check is already running.")
        }
        runningServerID = server.id
        defer { runningServerID = nil }

        let result = await perform(server)
        // Only a verdict about the server is kept. "Notifications are off" or a
        // refused publish says nothing about whether the server is wired up.
        if result.outcome == .working || result.outcome == .notConfigured {
            results[server.id] = result
            saveResults()
        }
        return result
    }

    private func perform(_ server: ServerSnapshot) async -> Result {
        guard server.usesRelay, let ntfyServer = server.ntfyServer, !ntfyServer.isNtfySH else {
            return finish(.unsupported)
        }
        guard await steps.isAuthorized() else { return finish(.notificationsOff) }
        guard steps.hasToken() else { return finish(.noToken) }

        let topic = makeTopic()
        let hash = ntfyServer.topicHash(topic)
        pendingHash = hash
        didArrive = false
        extensionPreferences?.setPendingPushCheckHash(hash)
        defer {
            pendingHash = nil
            extensionPreferences?.setPendingPushCheckHash(nil)
            let steps = self.steps
            Task { await steps.unregister(hash) }
        }

        let register = steps.register
        let registered: Bool
        do {
            registered = try await withDeadline(stepDeadline) { await register(hash) }
        } catch {
            return finish(.relayFailed, detail: SyncProblem(error).detail)
        }
        guard registered else {
            return finish(.relayFailed, detail: steps.relayProblem())
        }
        do {
            let (publish, deadline) = (steps.publish, stepDeadline)
            try await lanes.run(server.id) {
                try await withDeadline(deadline) { try await publish(server, topic) }
            }
        } catch NtfyError.unauthorized {
            return finish(.publishRefused)
        } catch NtfyError.termsNotAccepted {
            return finish(.termsNotAccepted)
        } catch {
            return finish(.publishFailed, detail: SyncProblem(error).detail)
        }
        return finish(await waitForArrival() ? .working : .notConfigured)
    }

    private func finish(_ outcome: Outcome, detail: String? = nil) -> Result {
        Result(outcome: outcome, checkedAt: now(), detail: detail)
    }

    private func waitForArrival() async -> Bool {
        if didArrive { return true }
        let timeout = self.timeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resolve(false)
        }
        let arrived = await withCheckedContinuation { arrival = $0 }
        timer.cancel()
        return arrived
    }

    private func resolve(_ arrived: Bool) {
        if arrived { didArrive = true }
        arrival?.resume(returning: arrived)
        arrival = nil
    }

    // MARK: - Arrival

    /// From `NotificationRouter`, for every push the app sees in front. True
    /// when it was the check's, which the router then doesn't show.
    func didReceivePush(hash: String) -> Bool {
        guard let pendingHash, hash == pendingHash else { return false }
        resolve(true)
        return true
    }

    /// After the extension's store-change signal: it may have seen the push
    /// while the app was in the background.
    func checkExtensionArrival() {
        guard let pendingHash, extensionPreferences?.arrivedPushCheckHash == pendingHash else { return }
        resolve(true)
    }

    // MARK: - Results

    func result(for serverID: UUID) -> Result? {
        results[serverID]
    }

    /// Drops results for servers that are gone, so a re-added server starts
    /// unchecked.
    func forgetServers(except kept: Set<UUID>) {
        let before = results.count
        results = results.filter { kept.contains($0.key) }
        if results.count != before { saveResults() }
    }

    private static func loadResults(from storage: any SettingsStoring) -> [UUID: Result] {
        guard let json = storage.string(forKey: resultsKey),
              let decoded = try? JSONDecoder().decode([String: Result].self, from: Data(json.utf8))
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: decoded.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
    }

    private func saveResults() {
        let encodable = Dictionary(uniqueKeysWithValues: results.map { ($0.key.uuidString, $0.value) })
        let json = (try? JSONEncoder().encode(encodable)).flatMap { String(data: $0, encoding: .utf8) }
        storage.setString(json, forKey: Self.resultsKey)
    }
}

nonisolated extension PushHealthCheck.Outcome {

    /// Settings' one-line status, and the check's headline.
    var summary: String {
        switch self {
        case .working: "Working"
        case .notConfigured: "Not configured"
        case .publishRefused: "Couldn't publish a test message"
        case .termsNotAccepted: SyncProblem.termsNotAccepted.title
        case .publishFailed: "Couldn't reach the server"
        case .relayFailed: "Couldn't reach the relay"
        case .notificationsOff: "Notifications are off"
        case .noToken: "Not registered for push yet"
        case .unsupported: "Not available for ntfy.sh"
        }
    }

    /// What to do about it.
    var advice: String {
        switch self {
        case .working:
            "Your server sent a test message and the relay delivered its push to this device."
        case .notConfigured:
            "The test message was published, but no push came back. Check that server.yml has the upstream-base-url below, that its base-url is exactly the address you added in Pondping, and that ntfy was restarted."
        case .publishRefused:
            "Your account isn't allowed to publish to a new topic, so the check can't run. An admin can allow it with: ntfy access <user> 'pondping-check-*' write-only"
        case .termsNotAccepted:
            SyncProblem.termsNotAccepted.detail
        case .publishFailed:
            "Pondping couldn't publish its test message to your server."
        case .relayFailed:
            "Pondping couldn't register the test topic with the relay."
        case .notificationsOff:
            "Allow notifications for Pondping, then check again."
        case .noToken:
            "Pondping hasn't received a push token from Apple yet. Check your connection and try again in a moment."
        case .unsupported:
            "ntfy.sh only sends instant pushes to the official ntfy app. Its topics update while Pondping is open and in the background."
        }
    }
}
