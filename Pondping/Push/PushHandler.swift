//
//  PushHandler.swift
//  Pondping
//

import Foundation

/// What the Notification Service Extension does with a relay push (#12), apart
/// from the extension itself, so a unit test can run it against a stub server
/// and an in-memory store.
///
/// The steps follow ntfy-ios's `NotificationService.handlePollRequest` (MIT,
/// see ACKNOWLEDGEMENTS.md): match the hash to a subscription, fetch the
/// message by its poll ID from the reader's own server, store it, and rewrite
/// the notification. Anything that goes wrong leaves the relay's generic "New
/// message" in place. A push is never dropped, because without Apple's
/// filtering entitlement it can't be.
nonisolated struct PushHandler: Sendable {

    /// `GET <server>/<topic>/json?poll=1&id=<id>`, which is
    /// `NtfyClient.message(id:topic:)` in the extension.
    typealias FetchMessage = @Sendable (
        _ server: NtfyServerURL,
        _ credentials: NtfyCredentials?,
        _ id: String,
        _ topic: String
    ) async throws -> NtfyMessage?

    /// Why the generic text stayed. Only for the extension's log and tests;
    /// nothing about the message is in it.
    enum GenericReason: Sendable, Equatable {
        case notARelayPayload
        case noMatchingSubscription
        case serverUnreadable
        case fetchFailed
        case messageGone
        case storeFailed
    }

    enum Outcome: Sendable, Equatable {
        case rewritten(PushNotificationContent, message: MessageSnapshot, server: ServerSnapshot)
        case generic(GenericReason)
        /// The push health check's own push (#13). Nothing is fetched: the
        /// check topic isn't a subscription, and its message says nothing.
        case pushCheck(hash: String)
    }

    let subscriptions: any SubscriptionStore
    let messages: any MessageStore
    let credentials: any NtfyCredentialStoring
    let fetchMessage: FetchMessage
    /// Deletes the downloaded files an update replaced (#101). No default, so
    /// a caller can't forget them.
    let removeFiles: @Sendable ([String]) -> Void
    /// Makes the generic text silent (#106). Called as soon as the push is
    /// known to be for a muted topic, or a message already read or alerted or
    /// too low in priority to sound (#138),
    /// so it also holds when the system's time runs out during the fetch. No
    /// default, so a caller can't forget it.
    let quietenGeneric: @Sendable () -> Void
    /// What this device has alerted for. Without one every push keeps its
    /// normal loudness and none is critical.
    var alerted: AlertedMessages?
    var emojiTable: [String: String] = EmojiTags.table
    /// `ExtensionPreferences.pendingPushCheckHash`, read when the push arrives.
    var pushCheckHash: String?
    /// Whether this device and reader allow critical alerts (#15). Off unless
    /// the extension says otherwise, so a test or a new caller can't make one
    /// by accident. Asked again after the fetch, and only that answer can make
    /// one: the server decides how long the fetch takes, and the reader may
    /// turn the topic's critical alerts off meanwhile (#106, X-eb05e1716b).
    var criticalAlerts: @Sendable () async -> CriticalAlerts.Gate = { .off }
    /// Called after each step with its name, so the extension can measure
    /// its memory step by step (#24).
    var checkpoint: @Sendable (String) -> Void = { _ in }

    func handle(userInfo: [AnyHashable: Any]) async -> Outcome {
        guard let payload = PushPayload(userInfo: userInfo) else { return .generic(.notARelayPayload) }
        return await handle(payload)
    }

    func handle(_ payload: PushPayload) async -> Outcome {
        if let pushCheckHash, payload.hash == pushCheckHash { return .pushCheck(hash: payload.hash) }
        guard let servers = try? await subscriptions.servers(),
              let stored = try? await subscriptions.subscriptions(),
              let target = RelayTargets(servers: servers, subscriptions: stored).target(for: payload.hash)
        else { return .generic(.noMatchingSubscription) }
        checkpoint("lookup")
        guard let address = try? NtfyServerURL(target.server.baseURL) else { return .generic(.serverUnreadable) }
        let pushed = MessageID(subscriptionID: target.subscription.id, ntfyID: payload.pollID)
        let topicKey = AlertedMessages.topicKey(server: address, topic: target.subscription.topic)
        await quietenGenericIfNeeded(pushed, topicKey: topicKey)

        // Read while the phone is locked: the items are saved
        // `AfterFirstUnlockThisDeviceOnly` (#3).
        let login = target.server.authKind == .none ? nil : (try? credentials.load(for: address)) ?? nil
        checkpoint("keychain")

        let fetched: NtfyMessage?
        do {
            fetched = try await fetchMessage(address, login, payload.pollID, target.subscription.topic)
        } catch {
            await quietenGenericIfNeeded(pushed, topicKey: topicKey)
            return .generic(.fetchFailed)
        }
        // Gone already: a short `cache-duration`, or deleted in the meantime.
        guard let fetched, fetched.event == .message else {
            await quietenGenericIfNeeded(pushed, topicKey: topicKey)
            return .generic(.messageGone)
        }
        checkpoint("fetch")

        let id = MessageID(subscriptionID: target.subscription.id, ntfyID: fetched.id)
        let gate: CriticalAlerts.Gate
        let subscription: SubscriptionSnapshot
        let snapshot: MessageSnapshot
        let muted: Set<UUID>
        do {
            // Never moves the `since=` marker (#4): if an earlier push was
            // dropped, the next catch-up still has to fetch it.
            let result = try await messages.upsert([fetched], subscriptionID: target.subscription.id, advancesSyncMarker: false)
            removeFiles(result.supersededAttachmentPaths)
            gate = await criticalAlerts()
            // Read again, because the topic may have been muted or the message
            // read while the server took its time (#106, F-775df0019b).
            let current = try await subscriptions.currentSubscriptions()
            guard let row = try await messages.currentMessage(id: id),
                  let followed = current.first(where: { $0.id == id.subscriptionID })
            else {
                await quietenGenericIfNeeded(pushed, topicKey: topicKey)
                return .generic(.storeFailed)
            }
            snapshot = row
            subscription = followed
            muted = Set(current.filter(\.isMuted).map(\.id))
        } catch {
            await quietenGenericIfNeeded(pushed, topicKey: topicKey)
            return .generic(.storeFailed)
        }
        checkpoint("upsert")

        let badge = (try? await messages.unreadCounts())?.badgeCount(mutedSubscriptionIDs: muted)
        checkpoint("badge")
        // From the fetched message, not the stored row: `apple` isn't stored.
        // The generic outcomes above never get here, so a push whose message
        // couldn't be read is never critical.
        func criticalVolume(isFirstAlert: Bool) -> Float? {
            CriticalAlerts.volume(
                priority: fetched.effectivePriority,
                apple: fetched.apple,
                subscriptionID: target.subscription.id,
                isMuted: subscription.isMuted,
                isFirstAlert: isFirstAlert,
                gate: gate
            )
        }
        // Claimed only when it may sound: a message delivered quietly hasn't
        // alerted, and silent ones would use up the record (#119,
        // F-59b09e8cb9). A low priority sounds only as a critical alert.
        let maySound = !snapshot.isRead && (
            PushNotificationContent.level(
                priority: snapshot.priority, isMuted: subscription.isMuted, isRepeat: false
            ).playsSound || criticalVolume(isFirstAlert: true) != nil
        )
        let sent = AlertedMessages.Sent(time: snapshot.time, originalTime: snapshot.originalTime)
        let claim: AlertedMessages.Claim = maySound
            ? alerted?.claim(id.ntfyID, sent: sent, topic: topicKey) ?? .unknown
            : .repeated
        var content = PushNotificationContent(
            message: snapshot,
            subscription: subscription,
            badge: badge,
            isRepeat: claim == .repeated,
            criticalVolume: criticalVolume(isFirstAlert: claim == .first),
            emojiTable: emojiTable
        )
        // Not `claim`: a message that can't sound is never claimed, and a
        // first push for one must still fetch its file (#126).
        if snapshot.attachment != nil {
            content.isRepeatedPush = alerted?.claimAttachment(id.ntfyID, topic: topicKey) == false
        }
        return .rewritten(content, message: snapshot, server: target.server)
    }

    /// Whether the push must stay quiet, on what's stored now. A state that
    /// can't be read leaves the generic text as the relay sent it, which is
    /// never critical.
    private func quietenGenericIfNeeded(_ id: MessageID, topicKey: String) async {
        let subscription = try? await subscriptions.currentSubscriptions().first { $0.id == id.subscriptionID }
        if subscription?.isMuted == true || alerted?.contains(id.ntfyID, topic: topicKey) == true {
            return quietenGeneric()
        }
        guard let row = try? await messages.currentMessage(id: id) else { return }
        if row.isRead { return quietenGeneric() }
        // Priority 1-2 is silent, and never in the alert record (#119), so
        // the row itself has to say so (#138, F-f8520c4759).
        guard !PushNotificationContent.level(priority: row.priority, isMuted: false, isRepeat: false).playsSound
        else { return }
        // Unless the publisher may have flagged it critical and the reader
        // allows that here. The flag isn't stored, and losing an alert is
        // worse than a generic sound, which is never critical itself.
        let couldBeCritical = await CriticalAlerts.volume(
            priority: row.priority,
            apple: NtfyAppleOptions(critical: true),
            subscriptionID: id.subscriptionID,
            isMuted: false,
            isFirstAlert: true,
            gate: criticalAlerts()
        ) != nil
        if !couldBeCritical { quietenGeneric() }
    }
}
