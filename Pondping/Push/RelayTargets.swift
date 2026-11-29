//
//  RelayTargets.swift
//  Pondping
//

import Foundation

/// Which subscriptions the relay should wake this device for, and the way back
/// from a push's hash to the subscription it's about (#12).
///
/// One type does both so registering and matching can't drift apart: a hash
/// the app registers is, by construction, one the extension can match.
///
/// A subscription is a target when its server `usesRelay` (every server except
/// ntfy.sh, which only wakes the official app, #20) and it isn't muted. **Muted
/// topics aren't registered at all.** A Notification Service Extension can't
/// drop a notification without Apple's filtering entitlement, so the only way
/// to keep a muted topic quiet is for the relay never to push it. Its messages
/// still arrive by catch-up and the live stream (#6).
nonisolated struct RelayTargets: Sendable {

    struct Target: Sendable, Equatable {
        let hash: String
        let server: ServerSnapshot
        let subscription: SubscriptionSnapshot
    }

    /// The relay takes at most 200 hashes per registration (its
    /// `docs/API.md`, "Limits"). Past that the registration is refused
    /// outright, so the list is cut to the first 200 in sidebar order and the
    /// rest go without push.
    static let maxHashes = 200

    let targets: [Target]

    init(servers: [ServerSnapshot], subscriptions: [SubscriptionSnapshot]) {
        let serversByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var targets: [Target] = []
        for subscription in subscriptions.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            guard let server = serversByID[subscription.serverID], server.usesRelay,
                  let ntfyServer = server.ntfyServer, !ntfyServer.isNtfySH
            else { continue }
            let hash = ntfyServer.topicHash(subscription.topic)
            guard seen.insert(hash).inserted else { continue }
            targets.append(Target(hash: hash, server: server, subscription: subscription))
        }
        self.targets = targets
    }

    /// What `PUT /v1/registrations` sends: the unmuted targets, at most
    /// `maxHashes`.
    var hashes: [String] {
        Array(targets.lazy.filter { !$0.subscription.isMuted }.map(\.hash).prefix(Self.maxHashes))
    }

    /// The subscription a push is for, or nil when no stored subscription
    /// hashes to it: one removed since it registered, or a test push's
    /// placeholder hash. Muted ones match too: a push can arrive between
    /// muting and the re-registration that follows, and the extension then
    /// delivers it quietly rather than as the generic text.
    func target(for hash: String) -> Target? {
        targets.first { $0.hash == hash }
    }
}
