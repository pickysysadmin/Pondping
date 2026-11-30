//
//  LinkDestination.swift
//  Pondping
//

import Foundation

/// Where an opened or pasted topic link takes the reader (#14).
///
/// Nothing here subscribes. A topic already in the sidebar opens, and
/// anything else goes to a sheet with the link filled in, where the reader
/// confirms. ntfy-ios PR 51 subscribes as its sheet appears; #14 asks for
/// a confirmation, because a QR code on a wall shouldn't be able to add a
/// topic, or make the app contact a server, by being scanned.
nonisolated enum LinkDestination: Equatable, Sendable {
    /// Already subscribed: open the topic.
    case topic(subscriptionID: UUID)
    /// The server is added: Subscribe, with it selected and the topic filled in.
    case subscribe(serverID: UUID)
    /// The server isn't added: Add Server, with the address filled in, and
    /// Subscribe after it.
    case addServer

    /// Matches on the normalised address, so `ntfy://Host/t` finds a server
    /// added as `https://host`. Ports count, as they do for the topic hash.
    static func resolve(
        _ link: NtfyLink,
        servers: [ServerSnapshot],
        subscriptions: [SubscriptionSnapshot]
    ) -> LinkDestination {
        guard let server = servers.first(where: { (try? NtfyServerURL($0.baseURL)) == link.server }) else {
            return .addServer
        }
        if let existing = subscriptions.first(where: { $0.serverID == server.id && $0.topic == link.topic }) {
            return .topic(subscriptionID: existing.id)
        }
        return .subscribe(serverID: server.id)
    }
}
