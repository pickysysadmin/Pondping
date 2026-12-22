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
    var emojiTable: [String: String] = EmojiTags.table
    /// `ExtensionPreferences.pendingPushCheckHash`, read when the push arrives.
    var pushCheckHash: String?
    /// Whether this device and reader allow critical alerts (#15). Off unless
    /// the extension says otherwise, so a test or a new caller can't make one
    /// by accident.
    var criticalAlerts: CriticalAlerts.Gate = .off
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
        // Read while the phone is locked: the items are saved
        // `AfterFirstUnlockThisDeviceOnly` (#3).
        let login = target.server.authKind == .none ? nil : (try? credentials.load(for: address)) ?? nil
        checkpoint("keychain")

        let fetched: NtfyMessage?
        do {
            fetched = try await fetchMessage(address, login, payload.pollID, target.subscription.topic)
        } catch {
            return .generic(.fetchFailed)
        }
        // Gone already: a short `cache-duration`, or deleted in the meantime.
        guard let fetched, fetched.event == .message else { return .generic(.messageGone) }
        checkpoint("fetch")

        let id = MessageID(subscriptionID: target.subscription.id, ntfyID: fetched.id)
        let snapshot: MessageSnapshot
        do {
            // Never moves the `since=` marker (#4): if an earlier push was
            // dropped, the next catch-up still has to fetch it.
            let result = try await messages.upsert([fetched], subscriptionID: target.subscription.id, advancesSyncMarker: false)
            removeFiles(result.supersededAttachmentPaths)
            guard let row = try await messages.message(id: id) else { return .generic(.storeFailed) }
            snapshot = row
        } catch {
            return .generic(.storeFailed)
        }
        checkpoint("upsert")

        let muted = Set(stored.filter(\.isMuted).map(\.id))
        let badge = (try? await messages.unreadCounts())?.badgeCount(mutedSubscriptionIDs: muted)
        checkpoint("badge")
        // From the fetched message, not the stored row: `apple` isn't stored.
        // The generic outcomes above never get here, so a push whose message
        // couldn't be read is never critical.
        let criticalVolume = CriticalAlerts.volume(
            priority: fetched.effectivePriority,
            apple: fetched.apple,
            subscriptionID: target.subscription.id,
            isMuted: target.subscription.isMuted,
            gate: criticalAlerts
        )
        let content = PushNotificationContent(
            message: snapshot,
            subscription: target.subscription,
            badge: badge,
            criticalVolume: criticalVolume,
            emojiTable: emojiTable
        )
        return .rewritten(content, message: snapshot, server: target.server)
    }
}
