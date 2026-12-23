//
//  CriticalAlertsTests.swift
//  PondpingTests
//

import Foundation
import Testing
import UserNotifications
@testable import Pondping

/// The critical-alert decision (#15), gate by gate. These pin the promises
/// in `docs/notes/13-critical-alerts.md`, which Apple's entitlement was
/// granted on: if one of these has to change, the note (and possibly Apple)
/// has to hear about it first.
@Suite("Critical alerts")
struct CriticalAlertsTests {

    let topic = UUID()

    /// Every gate open, so each test can close exactly one.
    var open: CriticalAlerts.Gate {
        CriticalAlerts.Gate(isEnabledInBuild: true, optedInSubscriptionIDs: [topic], isAllowedBySystem: true)
    }

    private func volume(
        priority: Int = 5,
        apple: NtfyAppleOptions? = nil,
        isMuted: Bool = false,
        isFirstAlert: Bool = true,
        gate: CriticalAlerts.Gate? = nil
    ) -> Float? {
        CriticalAlerts.volume(priority: priority, apple: apple, subscriptionID: topic, isMuted: isMuted, isFirstAlert: isFirstAlert, gate: gate ?? open)
    }

    @Test("With every gate open, priority 5 is critical at full volume")
    func allOpen() {
        #expect(volume() == 1)
    }

    // THREAT-MODEL I10
    @Test("Without the build flag, nothing is critical")
    func needsBuildFlag() {
        var gate = open
        gate.isEnabledInBuild = false
        #expect(volume(gate: gate) == nil)
        #expect(volume(apple: NtfyAppleOptions(critical: true), gate: gate) == nil)
    }

    // THREAT-MODEL I10
    @Test("A topic the reader didn't opt in is never critical")
    func needsOptIn() {
        var gate = open
        gate.optedInSubscriptionIDs = [UUID()]
        #expect(volume(gate: gate) == nil)
        #expect(volume(apple: NtfyAppleOptions(critical: true), gate: gate) == nil)
    }

    // THREAT-MODEL I10
    @Test("A muted topic is never critical")
    func mutedNever() {
        #expect(volume(isMuted: true) == nil)
        #expect(volume(apple: NtfyAppleOptions(critical: true), isMuted: true) == nil)
    }

    // THREAT-MODEL I10
    @Test("A repeat is never critical, whatever the publisher asks (#106)")
    func repeatNever() {
        #expect(volume(isFirstAlert: false) == nil)
        #expect(volume(apple: NtfyAppleOptions(critical: true), isFirstAlert: false) == nil)
    }

    // THREAT-MODEL I10
    @Test("Without the system's permission, nothing is critical")
    func needsPermission() {
        var gate = open
        gate.isAllowedBySystem = false
        #expect(volume(gate: gate) == nil)
    }

    // THREAT-MODEL I10
    @Test("The default gate is closed")
    func defaultIsOff() {
        #expect(volume(apple: NtfyAppleOptions(critical: true), gate: .off) == nil)
    }

    // THREAT-MODEL I10
    @Test("Without the publisher's flag, only priority 5 is critical", arguments: 1...5)
    func priorityAlone(_ priority: Int) {
        #expect((volume(priority: priority) != nil) == (priority == 5))
    }

    // THREAT-MODEL I10
    @Test("The publisher's explicit flag wins over the priority, both ways")
    func explicitFlagWins() {
        #expect(volume(priority: 5, apple: NtfyAppleOptions(critical: false)) == nil)
        #expect(volume(priority: 3, apple: NtfyAppleOptions(critical: true)) == 1)
        // An `apple` object without `critical` falls back to the priority.
        #expect(volume(priority: 5, apple: NtfyAppleOptions(volume: 0.5)) == 0.5)
        #expect(volume(priority: 4, apple: NtfyAppleOptions(volume: 0.5)) == nil)
    }

    // THREAT-MODEL I10
    @Test("The publisher's volume is used only inside (0, 1]",
          arguments: [(0.8, Float(0.8)), (1, 1), (0, 1), (-0.5, 1), (1.5, 1), (.nan, 1)])
    func volumeRange(_ requested: Double, _ expected: Float) {
        #expect(CriticalAlerts.volume(requested) == expected)
    }

    @Test("A critical decision makes the notification critical with sound")
    func content() {
        let subscription = PushSample.subscription("alerts")
        let message = PushSample.message(subscriptionID: subscription.id, priority: 5)
        let plain = PushNotificationContent(message: message, subscription: subscription, badge: nil)
        #expect(plain.interruptionLevel == .timeSensitive)
        #expect(plain.criticalVolume == nil)

        let critical = PushNotificationContent(message: message, subscription: subscription, badge: nil, criticalVolume: 0.7)
        #expect(critical.interruptionLevel == .critical)
        #expect(critical.playsSound)

        let notification = UNMutableNotificationContent()
        critical.apply(to: notification)
        #expect(notification.interruptionLevel == .critical)
        #expect(notification.sound != nil)
    }

    // MARK: - The opt-in store

    @Test("Opt-ins are per topic, start empty, and can only be pruned down")
    func optInStore() {
        let preferences = ExtensionPreferences(storage: InMemorySettingsStore())
        let a = UUID(), b = UUID()
        #expect(preferences.criticalAlertTopics.isEmpty)

        preferences.setCriticalAlerts(true, subscriptionID: a)
        preferences.setCriticalAlerts(true, subscriptionID: b)
        #expect(preferences.criticalAlertTopics == [a, b])

        preferences.setCriticalAlerts(false, subscriptionID: a)
        #expect(preferences.criticalAlertTopics == [b])

        // Retaining never adds a topic that wasn't opted in.
        preferences.retainCriticalAlertTopics([a, b])
        #expect(preferences.criticalAlertTopics == [b])
        preferences.retainCriticalAlertTopics([a])
        #expect(preferences.criticalAlertTopics.isEmpty)
    }

    @Test("A stored value this build can't read means no topics, not all of them")
    func unreadableIsEmpty() {
        let storage = InMemorySettingsStore()
        storage.setString("all,*,not-a-uuid", forKey: ExtensionPreferences.Key.criticalAlertTopics)
        #expect(ExtensionPreferences(storage: storage).criticalAlertTopics.isEmpty)
    }

    // MARK: - The extension's path

    // THREAT-MODEL I10
    @Test("The push handler makes an opted-in priority-5 message critical, and nothing else")
    func handler() async throws {
        let store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let subscription = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let payload = PushSample.userInfo(hash: RelayTargetsTests.alertsHash)
        let records = FileManager.default.temporaryDirectory.appending(path: "PondpingTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: records) }

        func level(priority: Int, apple: NtfyAppleOptions? = nil, gate: CriticalAlerts.Gate) async -> UNNotificationInterruptionLevel? {
            let handler = PushHandler(
                subscriptions: store,
                messages: store,
                credentials: EphemeralCredentialStore(),
                fetchMessage: { _, _, id, topic in
                    NtfyMessage(id: id, time: TestDate.reference, topic: topic, message: "Water detected", priority: priority, apple: apple)
                },
                removeFiles: { _ in },
                quietenGeneric: {},
                // A new record each time: the same message again is a repeat (#106).
                alerted: AlertedMessages(directory: records.appending(path: UUID().uuidString)),
                emojiTable: [:],
                criticalAlerts: { gate }
            )
            guard case .rewritten(let content, _, _) = await handler.handle(userInfo: payload) else { return nil }
            return content.interruptionLevel
        }

        let optedIn = CriticalAlerts.Gate(isEnabledInBuild: true, optedInSubscriptionIDs: [subscription.id], isAllowedBySystem: true)
        #expect(await level(priority: 5, gate: optedIn) == .critical)
        #expect(await level(priority: 4, gate: optedIn) == .timeSensitive)
        #expect(await level(priority: 5, apple: NtfyAppleOptions(critical: false), gate: optedIn) == .timeSensitive)
        #expect(await level(priority: 5, gate: .off) == .timeSensitive)
    }

    @Test("The flag and the constant agree")
    func flagMatchesBuild() {
        #if CRITICAL_ALERTS
        #expect(CriticalAlerts.isEnabledInBuild)
        #else
        #expect(!CriticalAlerts.isEnabledInBuild)
        #endif
    }
}
