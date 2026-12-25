//
//  ReplayedPushTests.swift
//  PondpingTests
//

import Foundation
import Synchronization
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
    let record: AlertedMessages
    let quietened = Recorder()

    init() async throws {
        file = try TemporaryStoreFile()
        record = file.alertRecord()
        app = try file.makeStore(alerted: record)
        let server = try await app.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        subscription = try await app.addSubscription(topic: "alerts", serverID: server.id)
        store = try file.makeStore(alerted: record)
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

    // MARK: - X-f55c727aee (#126)

    private func isRepeated(_ outcome: PushHandler.Outcome) -> Bool? {
        guard case .rewritten(let content, _, _) = outcome else { return nil }
        return content.isRepeatedPush
    }

    private nonisolated static func withFile(_ id: String, priority: Int) -> NtfyMessage {
        NtfyMessage(
            id: id, sequenceID: "abcDEF123456", time: TestDate.reference, topic: "alerts", message: "Log", priority: priority,
            attachment: NtfyAttachment(name: "a.log", url: "https://ntfy.example.com/file/\(id).log")
        )
    }

    // THREAT-MODEL I16f
    @Test("X-f55c727aee: the second push for a file is marked a repeat, a message that can't sound included (#126)",
          arguments: [5, 1])
    func x_f55c727aee_marked(priority: Int) async {
        defer { file.remove() }
        let fetch: PushHandler.FetchMessage = { _, _, id, _ in Self.withFile(id, priority: priority) }
        #expect(isRepeated(await push(alerted: record, fetch: fetch)) == false)
        #expect(isRepeated(await push(alerted: record, fetch: fetch)) == true)
        // An update is a new message, not a repeat.
        #expect(isRepeated(await push("abcDEF123457", alerted: record, fetch: fetch)) == false)
    }

    // THREAT-MODEL I16f
    @Test("X-f55c727aee: a message already stored and read still gets its file on the first push (#126)")
    func x_f55c727aee_readIsNotRepeated() async throws {
        defer { file.remove() }
        try await app.upsert([Self.withFile(id.ntfyID, priority: 3)], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(id, true)
        let fetch: PushHandler.FetchMessage = { _, _, id, _ in Self.withFile(id, priority: 3) }
        #expect(isRepeated(await push(alerted: record, fetch: fetch)) == false)
    }

    // THREAT-MODEL I10
    @Test("Without a working record a push keeps its priority's loudness but isn't critical")
    func noRecord() async throws {
        defer { file.remove() }
        #expect(level(await push(alerted: nil)) == .timeSensitive)
        // A file where the folder should be, so nothing can be written.
        let blocked = file.directory.appending(path: "blocked")
        try Data().write(to: blocked)
        #expect(level(await push(alerted: AlertedMessages(directory: blocked))) == .timeSensitive)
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
    @Test("F-f8520c4759: a stored priority 1-2 message's generic text is silent, before the fetch and after (#138)",
          arguments: [1, 2])
    func f_f8520c4759_lowPriority(priority: Int) async throws {
        defer { file.remove() }
        try await app.upsert([Self.quiet(priority)], subscriptionID: subscription.id, advancesSyncMarker: true)
        let quietened = quietened
        let outcome = await push(alerted: record, fetch: { _, _, _, _ in
            #expect(!quietened.values.isEmpty, "running out of time is covered too")
            throw URLError(.timedOut)
        }, gate: { .off })
        #expect(outcome == .generic(.fetchFailed))
        #expect(!record.contains(id.ntfyID, topic: try Self.key()), "silent messages stay out of the record (#119)")
    }

    // THREAT-MODEL I11
    @Test("F-f8520c4759: a low-priority message stored during a fetch that finds nothing is silent too (#138)")
    func f_f8520c4759_storedDuringFetch() async throws {
        defer { file.remove() }
        let (app, topic) = (app, subscription.id)
        let outcome = await push(alerted: record, fetch: { _, _, _, _ in
            try await app.upsert([Self.quiet(1)], subscriptionID: topic, advancesSyncMarker: true)
            return nil
        }, gate: { .off })
        #expect(outcome == .generic(.messageGone))
        #expect(!quietened.values.isEmpty)
    }

    @Test("A low priority the publisher may have flagged critical keeps the generic sound where critical alerts are on (#138)")
    func lowPriorityWithCriticalAlertsKeepsItsSound() async throws {
        defer { file.remove() }
        try await app.upsert([Self.quiet(1)], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(await push(alerted: record) { _, _, _, _ in nil } == .generic(.messageGone))
        #expect(quietened.values.isEmpty)
    }

    @Test("A stored message that may sound keeps the generic sound (#138)", arguments: [3, 4, 5])
    func normalPriorityKeepsItsSound(priority: Int) async throws {
        defer { file.remove() }
        try await app.upsert([Self.quiet(priority)], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(await push(alerted: record, fetch: { _, _, _, _ in nil }, gate: { .off }) == .generic(.messageGone))
        #expect(quietened.values.isEmpty)
    }

    private nonisolated static func quiet(_ priority: Int) -> NtfyMessage {
        NtfyMessage(id: "abcDEF123456", time: TestDate.reference, topic: "alerts", message: "Backup done", priority: priority)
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

    /// A clock the test moves by hand.
    private nonisolated final class Clock: Sendable {
        private let date: Mutex<Date>
        init(_ start: Date = TestDate.storeNow) { date = Mutex(start) }
        var now: Date { date.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
    }

    private nonisolated static func key(_ address: String = "https://ntfy.example.com", topic: String = "alerts") throws -> String {
        AlertedMessages.topicKey(server: try NtfyServerURL(address), topic: topic)
    }

    private nonisolated static func sent(_ seconds: TimeInterval) -> AlertedMessages.Sent {
        AlertedMessages.Sent(time: TestDate.reference.addingTimeInterval(seconds))
    }

    /// A message `seconds` after `message()`, fetched whatever the poll ID.
    private nonisolated static func fetching(after seconds: TimeInterval) -> PushHandler.FetchMessage {
        { _, _, id, _ in
            NtfyMessage(id: id, time: TestDate.reference.addingTimeInterval(seconds), topic: "alerts", message: "Next", priority: 5)
        }
    }

    // THREAT-MODEL I10, I11
    @Test("F-78dbe143e9: a topic's record keeps its newest, and what it drops is never first again")
    func f_78dbe143e9_recordBounds() throws {
        defer { file.remove() }
        let (topic, other) = (try Self.key(), try Self.key(topic: "other"))
        func claim(_ n: Int) -> AlertedMessages.Claim {
            record.claim("m\(n)", sent: Self.sent(Double(n)), topic: topic)
        }
        for n in 0..<AlertedMessages.limit { #expect(claim(n) == .first) }
        #expect(claim(0) == .repeated)
        #expect(claim(AlertedMessages.limit) == .first)
        #expect(!record.contains("m0", topic: topic))
        #expect(record.contains("m1", topic: topic))
        #expect(claim(0) == .forgotten)
        #expect(claim(0) == .repeated, "it's on the list again")
        #expect(record.claim("m1", sent: Self.sent(1), topic: other) == .first, "another topic's record")
    }

    // THREAT-MODEL I10, I11
    @Test("F-59b09e8cb9: silent messages don't use up the record")
    func f_59b09e8cb9_silentNotRecorded() async throws {
        defer { file.remove() }
        for priority in 1...2 {
            let id = "abcDEF00000\(priority)"
            let outcome = await push(id, alerted: record) { _, _, id, _ in
                NtfyMessage(id: id, time: TestDate.reference, topic: "alerts", message: "Quiet", priority: priority)
            }
            #expect(level(outcome) == .passive)
            #expect(!record.contains(id, topic: try Self.key()))
        }
        // One the publisher flags sounds, so it's recorded, and sounds once.
        let flagged: PushHandler.FetchMessage = { _, _, id, _ in
            NtfyMessage(
                id: id, time: TestDate.reference, topic: "alerts", message: "Loud", priority: 1,
                apple: NtfyAppleOptions(critical: true)
            )
        }
        #expect(level(await push("abcDEF000003", alerted: record, fetch: flagged)) == .critical)
        #expect(level(await push("abcDEF000003", alerted: record, fetch: flagged)) == .passive)
    }

    // THREAT-MODEL I10, I11
    @Test("F-59b09e8cb9: another topic's flood doesn't bring a message's sound back")
    func f_59b09e8cb9_flood() async throws {
        defer { file.remove() }
        let other = try Self.key(topic: "other")
        #expect(level(await push(alerted: record)) == .critical)
        for n in 0...AlertedMessages.limit { _ = record.claim("m\(n)", sent: Self.sent(Double(n)), topic: other) }
        #expect(level(await push(alerted: record)) == .passive)
    }

    // THREAT-MODEL I10
    @Test("X-46b70fe351: a read message the cap trimmed sounds if it's pushed again, but isn't critical")
    func x_46b70fe351_trimmed() async throws {
        defer { file.remove() }
        let newer = NtfyMessage(id: "abcDEF123457", time: TestDate.reference.addingTimeInterval(1), topic: "alerts", message: "New")
        try await app.upsert([Self.message(), newer], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(id, true)
        #expect(try await app.trim(subscriptionID: subscription.id, keeping: 1).messageCount == 1)
        #expect(level(await push(alerted: record)) == .timeSensitive)
        #expect(level(await push(alerted: record)) == .passive, "and only once")
        #expect(level(await push("abcDEF123458", alerted: record, fetch: Self.fetching(after: 2))) == .critical, "a later one is new")
    }

    @Test("X-46b70fe351: nothing is trimmed while the record can't be written")
    func x_46b70fe351_trimWaits() async throws {
        defer { file.remove() }
        let blocked = file.directory.appending(path: "blocked")
        try Data().write(to: blocked)
        let app = try file.makeStore(alerted: AlertedMessages(directory: blocked))
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        #expect(try await app.trim(subscriptionID: subscription.id, keeping: 0).messageCount == 0)
        #expect(try await app.message(id: id) != nil)
    }

    // THREAT-MODEL I10
    @Test("X-46b70fe351: a read message whose tombstone was dropped isn't critical either")
    func x_46b70fe351_droppedTombstone() async throws {
        defer { file.remove() }
        let app = SwiftDataStore(
            modelContainer: try PondpingSchema.container(.file(file.url)), alerted: record,
            now: { TestDate.storeNow }, tombstonesPerTopic: 0
        )
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(id, true)
        try await app.deleteAllRead()
        #expect(level(await push(alerted: record)) == .timeSensitive)
    }

    // THREAT-MODEL I10
    @Test("X-46b70fe351: nor is a read one the server deleted in the second it was sent, which leaves no tombstone")
    func x_46b70fe351_deletedInItsSecond() async throws {
        defer { file.remove() }
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(id, true)
        try await app.deleteMessages(deletedAt: [id.ntfyID: TestDate.reference], subscriptionID: subscription.id)
        #expect(level(await push(alerted: record)) == .timeSensitive)
    }

    // THREAT-MODEL I10
    @Test("X-46b70fe351: nor is an older version of a read one, replayed over an update sent in the same second")
    func x_46b70fe351_sameSecondVersion() async throws {
        defer { file.remove() }
        // Two updates. The original itself is known by its id, and kept out.
        let sequence = id.ntfyID
        func update(_ id: String) -> NtfyMessage {
            NtfyMessage(id: id, sequenceID: sequence, time: TestDate.reference, topic: "alerts", message: id, priority: 5)
        }
        let (older, newer) = (update("abcDEF123457"), update("abcDEF123458"))
        try await app.upsert([Self.message(), older, newer], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.setRead(MessageID(subscriptionID: subscription.id, ntfyID: newer.id), true)
        #expect(level(await push(older.id, alerted: record) { _, _, _, _ in older }) == .timeSensitive)
    }

    // THREAT-MODEL I10, I11
    @Test("X-d49a274632: a topic or server added again still knows what alerted", arguments: [false, true])
    func x_d49a274632_addedAgain(removesServer: Bool) async throws {
        defer { file.remove() }
        // One that alerted, and one that was only stored.
        #expect(level(await push(alerted: record)) == .critical)
        let stored = NtfyMessage(
            id: "abcDEF123457", time: TestDate.reference.addingTimeInterval(1), topic: "alerts", message: "Stored", priority: 5
        )
        try await app.upsert([stored], subscriptionID: subscription.id, advancesSyncMarker: false)

        let again: SubscriptionSnapshot
        if removesServer {
            try await app.deleteServer(id: subscription.serverID)
            let server = try await app.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
            again = try await app.addSubscription(topic: "alerts", serverID: server.id)
        } else {
            try await app.deleteSubscription(id: subscription.id)
            again = try await app.addSubscription(topic: "alerts", serverID: subscription.serverID)
        }
        #expect(again.id != subscription.id)
        let gate = CriticalAlerts.Gate(isEnabledInBuild: true, optedInSubscriptionIDs: [again.id], isAllowedBySystem: true)
        #expect(level(await push(alerted: record, gate: { gate })) == .passive)
        #expect(level(await push(stored.id, alerted: record, fetch: { _, _, _, _ in stored }, gate: { gate })) == .timeSensitive)
        #expect(level(await push("abcDEF123458", alerted: record, fetch: Self.fetching(after: 2), gate: { gate })) == .critical, "a later one is new")
    }

    // THREAT-MODEL I10
    @Test("X-d49a274632: what was deleted before the topic was removed counts too")
    func x_d49a274632_tombstones() async throws {
        defer { file.remove() }
        try await app.upsert([Self.message()], subscriptionID: subscription.id, advancesSyncMarker: false)
        _ = try await app.deleteMessages([id], sendsToServer: false)
        try await app.deleteSubscription(id: subscription.id)
        #expect(record.claim(id.ntfyID, sent: Self.sent(0), topic: try Self.key()) == .forgotten)
    }

    // THREAT-MODEL I10
    @Test("X-d49a274632: a server's address in another spelling has the same record, and another server's never does")
    func x_d49a274632_spelling() throws {
        defer { file.remove() }
        for same in ["https://ntfy.example.com:443", "https://NTFY.example.com./"] {
            #expect(try Self.key(same) == Self.key())
        }
        for other in ["http://ntfy.example.com", "https://ntfy.example.com:8443", "https://ntfy2.example.com"] {
            #expect(try Self.key(other) != Self.key())
        }
        #expect(try Self.key(topic: "other") != Self.key())
    }

    @Test("A removed topic's record goes after 30 days, and a followed one's never does")
    func removedTopicExpires() async throws {
        defer { file.remove() }
        let clock = Clock()
        let record = file.alertRecord(now: { clock.now })
        let app = try file.makeStore(alerted: record)
        let topic = try Self.key()
        #expect(record.claim(id.ntfyID, sent: Self.sent(0), topic: topic) == .first)
        func prune(afterDays days: Double) async throws {
            clock.advance(days * 86_400)
            try await app.prune(RetentionRules(), now: TestDate.reference)
        }
        try await prune(afterDays: 40)
        #expect(record.contains(id.ntfyID, topic: topic), "followed")

        try await app.deleteSubscription(id: subscription.id)
        try await prune(afterDays: 29)
        #expect(record.contains(id.ntfyID, topic: topic))
        _ = try await app.addSubscription(topic: "alerts", serverID: subscription.serverID)
        try await prune(afterDays: 2)
        #expect(record.contains(id.ntfyID, topic: topic), "added again in time")

        try await app.deleteServer(id: subscription.serverID)
        try await prune(afterDays: 31)
        #expect(record.claim(id.ntfyID, sent: Self.sent(0), topic: topic) == .first, "nothing is kept of it")
    }

    // THREAT-MODEL I10
    @Test("A forgotten message from the future isn't new when it's delivered again")
    func forgottenFuture() throws {
        defer { file.remove() }
        let clock = Clock(TestDate.reference)
        let record = file.alertRecord(now: { clock.now })
        let topic = try Self.key()
        let ahead = TestDate.reference.addingTimeInterval(300)
        func limited(_ original: Date) -> AlertedMessages.Sent {
            AlertedMessages.Sent(time: clock.now.addingTimeInterval(30), originalTime: original)
        }
        #expect(record.forget(through: limited(ahead), topic: topic))

        // Later, so limited to a later time than it was forgotten with.
        clock.advance(60)
        #expect(record.claim("again", sent: limited(ahead), topic: topic) == .forgotten)
        #expect(record.claim("new", sent: limited(ahead.addingTimeInterval(1)), topic: topic) == .first)
        #expect(record.claim("honest", sent: AlertedMessages.Sent(time: clock.now), topic: topic) == .first)
        // And once its time has come, so it isn't limited at all.
        clock.advance(300)
        #expect(record.claim("arrived", sent: AlertedMessages.Sent(time: ahead), topic: topic) == .forgotten)
        #expect(record.claim("next", sent: AlertedMessages.Sent(time: ahead.addingTimeInterval(1)), topic: topic) == .first)
    }

    // THREAT-MODEL I10
    @Test("The store tells the record the server's own time of a trimmed message from the future")
    func trimmedFuture() async throws {
        defer { file.remove() }
        let ahead = TestDate.storeNow.addingTimeInterval(300)
        let message = NtfyMessage(id: id.ntfyID, time: ahead, topic: "alerts", message: "Early", priority: 5)
        try await app.upsert([message], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await app.trim(subscriptionID: subscription.id, keeping: 0)
        let again = AlertedMessages.Sent(time: TestDate.storeNow.addingTimeInterval(90), originalTime: ahead)
        #expect(record.claim(id.ntfyID, sent: again, topic: try Self.key()) == .forgotten)
    }

    // THREAT-MODEL I10
    @Test("A damaged record has forgotten everything, and then works again")
    func damagedRecord() throws {
        defer { file.remove() }
        let topic = try Self.key()
        #expect(record.claim("a", sent: Self.sent(0), topic: topic) == .first)
        try Data("{".utf8).write(to: record.directory.appending(path: topic + ".json"))
        #expect(record.claim("a", sent: Self.sent(0), topic: topic) == .forgotten)
        #expect(record.claim("a", sent: Self.sent(0), topic: topic) == .repeated)
        let after = AlertedMessages.Sent(time: TestDate.storeNow.addingTimeInterval(31))
        #expect(record.claim("b", sent: after, topic: topic) == .first)
    }

    // THREAT-MODEL I10
    @Test("X-3b2875aee9: while another process has the record, a message isn't critical")
    func x_3b2875aee9_locked() async throws {
        defer { file.remove() }
        #expect(record.claim("other", sent: Self.sent(0), topic: try Self.key()) == .first)
        // A lock belongs to the open file, so a second one in this process
        // stands in for another process.
        let descriptor = open(record.directory.appending(path: "lock").path(percentEncoded: false), O_RDWR | O_EXLOCK | O_NONBLOCK)
        try #require(descriptor >= 0)
        #expect(level(await push(alerted: record)) == .timeSensitive)
        close(descriptor)
        #expect(level(await push(alerted: record)) == .critical, "nothing was recorded, so it's still the first")
    }

    // THREAT-MODEL I10
    @Test("X-3b2875aee9: of many copies at once, one is first")
    func x_3b2875aee9_concurrentClaims() async throws {
        defer { file.remove() }
        let (record, topic) = (record, try Self.key())
        let claims = await withTaskGroup(of: AlertedMessages.Claim.self) { group in
            for _ in 0..<50 {
                group.addTask { @concurrent in record.claim("m", sent: Self.sent(0), topic: topic) }
            }
            var claims: [AlertedMessages.Claim] = []
            for await claim in group { claims.append(claim) }
            return claims
        }
        #expect(claims.count { $0 == .first } == 1)
        #expect(claims.count { $0 == .repeated } == 49)
    }
}
