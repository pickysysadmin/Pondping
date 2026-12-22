//
//  ReplayedPushTests.swift
//  PondpingTests
//

import Foundation
import Testing
import UserNotifications
@testable import Pondping

/// A push sounds once, and by the reader's choices as they are after the
/// fetch (#106). Tests are named after the fourth audit's findings.
@Suite("Replayed pushes")
struct ReplayedPushTests {

    let file: TemporaryStoreFile
    /// The extension's store, and the app's on the same file.
    let store: SwiftDataStore
    let app: SwiftDataStore
    let subscription: SubscriptionSnapshot
    let record = AlertedMessages(storage: InMemorySettingsStore())
    let quietened = Recorder()

    init() async throws {
        file = try TemporaryStoreFile()
        app = try file.makeStore()
        let server = try await app.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        subscription = try await app.addSubscription(topic: "alerts", serverID: server.id)
        store = try file.makeStore()
    }

    private var id: MessageID { MessageID(subscriptionID: subscription.id, ntfyID: "abcDEF123456") }
    private var gate: CriticalAlerts.Gate {
        CriticalAlerts.Gate(isEnabledInBuild: true, optedInSubscriptionIDs: [subscription.id], isAllowedBySystem: true)
    }

    private nonisolated static func message(_ id: String = "abcDEF123456") -> NtfyMessage {
        NtfyMessage(id: id, time: TestDate.reference, topic: "alerts", message: "Water detected", priority: 5)
    }

    private func push(
        _ pollID: String = "abcDEF123456",
        alerted: AlertedMessages?,
        fetch: @escaping PushHandler.FetchMessage = { _, _, id, _ in ReplayedPushTests.message(id) },
        gate: (@Sendable () async -> CriticalAlerts.Gate)? = nil
    ) async -> PushHandler.Outcome {
        let open = self.gate
        let quietened = quietened
        return await PushHandler(
            subscriptions: store, messages: store, credentials: EphemeralCredentialStore(),
            fetchMessage: fetch, removeFiles: { _ in }, quietenGeneric: { quietened.record("quiet") },
            alerted: alerted, emojiTable: [:], criticalAlerts: gate ?? { open }
        ).handle(userInfo: PushSample.userInfo(hash: RelayTargetsTests.alertsHash, pollID: pollID))
    }

    private func level(_ outcome: PushHandler.Outcome) -> UNNotificationInterruptionLevel? {
        guard case .rewritten(let content, _, _) = outcome else { return nil }
        #expect(content.playsSound == (content.interruptionLevel != .passive))
        #expect((content.criticalVolume != nil) == (content.interruptionLevel == .critical))
        return content.interruptionLevel
    }

    // MARK: - F-40de24b780

    // THREAT-MODEL I10, I11
    @Test("F-40de24b780: the same push again is silent and not critical")
    func f_40de24b780_replayed() async {
        defer { file.remove() }
        #expect(level(await push(alerted: record)) == .critical)
        #expect(level(await push(alerted: record)) == .passive)
    }

    // THREAT-MODEL I10, I11
    @Test("F-40de24b780: a message read before its push is silent")
    func f_40de24b780_read() async throws {
        defer { file.remove() }
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(id, true)
        #expect(level(await push(alerted: record)) == .passive)
    }

    // THREAT-MODEL I10, I11
    @Test("F-40de24b780: a message read while the server answers is silent")
    func f_40de24b780_readDuringFetch() async throws {
        defer { file.remove() }
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        let (app, id) = (app, id)
        let outcome = await push(alerted: record) { _, _, pollID, _ in
            try await app.setRead(id, true)
            return Self.message(pollID)
        }
        #expect(level(outcome) == .passive)
    }

    @Test("A message the live stream stored first still alerts")
    func storedIsNotAlerted() async throws {
        defer { file.remove() }
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(level(await push(alerted: record)) == .critical)
        #expect(quietened.values.isEmpty)
    }

    @Test("An update to a message that alerted is new, so it alerts")
    func updateAlerts() async {
        defer { file.remove() }
        #expect(level(await push(alerted: record)) == .critical)
        let update = NtfyMessage(
            id: "abcDEF123457", sequenceID: "abcDEF123456", time: TestDate.reference.addingTimeInterval(5),
            topic: "alerts", message: "Still wet", priority: 5
        )
        #expect(level(await push("abcDEF123457", alerted: record) { _, _, _, _ in update }) == .critical)
    }

    @Test("A push whose message couldn't be fetched hasn't alerted, so the next one does")
    func failedFetchIsNotAlerted() async {
        defer { file.remove() }
        #expect(await push(alerted: record) { _, _, _, _ in throw URLError(.timedOut) } == .generic(.fetchFailed))
        #expect(quietened.values.isEmpty)
        #expect(level(await push(alerted: record)) == .critical)
    }

    // THREAT-MODEL I10
    @Test("Without a working record a push keeps its priority's loudness but isn't critical")
    func noRecord() async {
        defer { file.remove() }
        #expect(level(await push(alerted: nil)) == .timeSensitive)
        #expect(level(await push(alerted: AlertedMessages(storage: DroppingSettingsStore()))) == .timeSensitive)
    }

    // MARK: - X-eb05e1716b, F-775df0019b

    // THREAT-MODEL I10
    @Test("X-eb05e1716b: turning critical alerts off during the fetch counts")
    func x_eb05e1716b_optOutDuringFetch() async {
        defer { file.remove() }
        let preferences = ExtensionPreferences(storage: InMemorySettingsStore())
        let topic = subscription.id
        preferences.setCriticalAlerts(true, subscriptionID: topic)
        let outcome = await push(alerted: record, fetch: { _, _, id, _ in
            preferences.setCriticalAlerts(false, subscriptionID: topic)
            return Self.message(id)
        }, gate: {
            CriticalAlerts.Gate(
                isEnabledInBuild: true, optedInSubscriptionIDs: preferences.criticalAlertTopics, isAllowedBySystem: true
            )
        })
        #expect(level(outcome) == .timeSensitive)
    }

    // THREAT-MODEL I10, I11
    @Test("F-775df0019b: muting in the app during the fetch counts, for the badge too")
    func f_775df0019b_muteDuringFetch() async throws {
        defer { file.remove() }
        let (app, topic) = (app, subscription.id)
        let outcome = await push(alerted: record) { _, _, id, _ in
            try await app.setMuted(true, subscriptionID: topic)
            return Self.message(id)
        }
        #expect(level(outcome) == .passive)
        guard case .rewritten(let content, _, _) = outcome else { return }
        #expect(content.badge == 0)
    }

    // MARK: - F-ad3f18cb51

    // THREAT-MODEL I11
    @Test("F-ad3f18cb51: a muted topic's generic text is silenced before the fetch, so a timeout is too")
    func f_ad3f18cb51_muted() async throws {
        defer { file.remove() }
        try await app.setMuted(true, subscriptionID: subscription.id)
        let quietened = quietened
        let outcome = await push(alerted: record) { _, _, _, _ in
            #expect(!quietened.values.isEmpty)
            return nil
        }
        #expect(outcome == .generic(.messageGone))
    }

    // THREAT-MODEL I11
    @Test("F-ad3f18cb51: a topic muted during a fetch that fails is silenced too")
    func f_ad3f18cb51_mutedDuringFetch() async throws {
        defer { file.remove() }
        let (app, topic) = (app, subscription.id)
        let outcome = await push(alerted: record) { _, _, _, _ in
            try await app.setMuted(true, subscriptionID: topic)
            throw URLError(.timedOut)
        }
        #expect(outcome == .generic(.fetchFailed))
        #expect(!quietened.values.isEmpty)
    }

    // THREAT-MODEL I11
    @Test("F-40de24b780: a replay of an alerted message that's gone is silent")
    func f_40de24b780_goneAfterAlert() async {
        defer { file.remove() }
        _ = await push(alerted: record)
        #expect(await push(alerted: record) { _, _, _, _ in nil } == .generic(.messageGone))
        #expect(!quietened.values.isEmpty)
    }

    // THREAT-MODEL I11
    @Test("Quietening the relay's text takes its sound away")
    func quieten() {
        defer { file.remove() }
        let content = UNMutableNotificationContent()
        content.body = "New message"
        content.sound = .default
        PushNotificationContent.quieten(content)
        #expect(content.interruptionLevel == .passive)
        #expect(content.sound == nil)
        #expect(content.body == "New message")
    }

    // MARK: - The record

    @Test("The record keeps the newest, per topic, and only the first claim is first")
    func recordBounds() {
        defer { file.remove() }
        let topic = UUID()
        func id(_ n: Int) -> MessageID { MessageID(subscriptionID: topic, ntfyID: "m\(n)") }
        for n in 0..<AlertedMessages.limit { #expect(record.claim(id(n)) == .first) }
        #expect(record.claim(id(0)) == .repeated)
        #expect(record.claim(id(AlertedMessages.limit)) == .first)
        #expect(!record.contains(id(0)))
        #expect(record.contains(id(1)))
        #expect(record.claim(MessageID(subscriptionID: UUID(), ntfyID: "m1")) == .first, "another server's topic")
    }

    @Test("Of many copies at once, one is first")
    func concurrentClaims() async {
        defer { file.remove() }
        let (record, id) = (record, id)
        let firsts = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<50 { group.addTask { @concurrent in record.claim(id) == .first } }
            var count = 0
            for await isFirst in group where isFirst { count += 1 }
            return count
        }
        #expect(firsts == 1)
    }
}

/// Storage whose writes are lost, as when the App Group suite can't be written.
nonisolated private struct DroppingSettingsStore: SettingsStoring {
    func double(forKey key: String) -> Double? { nil }
    func string(forKey key: String) -> String? { nil }
    func bool(forKey key: String) -> Bool? { nil }
    func setDouble(_ value: Double?, forKey key: String) {}
    func setString(_ value: String?, forKey key: String) {}
    func setBool(_ value: Bool?, forKey key: String) {}
}
