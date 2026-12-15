//
//  NtfyAPI.swift
//  Pondping
//

import Foundation

/// The part of the ntfy API that sync and the add-server flow use (#6).
///
/// A protocol so `SyncEngine`'s tests can hand it a scripted server, and so a
/// UI-test launch never opens a socket: the UI-test fixture's servers include
/// `ntfy.sh`, which a real client would happily stream from. `NtfyClient`
/// is the one real conformance.
nonisolated protocol NtfyAPI: Sendable {
    func poll(topics: [String], since: NtfySince) async throws -> [NtfyMessage]
    func config() async throws -> NtfyServerConfig?
    func verifyCredentials() async throws
    /// A live subscription that reconnects by itself (`NtfySubscription`).
    func events(topics: [String]) -> AsyncStream<NtfySubscription.Event>
    /// Marks a sequence read on the server (#28). See `NtfyClient.clear`.
    func clear(topic: String, sequenceID: String) async throws
    /// Deletes a sequence on the server (#42). See `NtfyClient.delete`.
    func delete(topic: String, sequenceID: String) async throws
}

/// Builds the API for one server with its credentials.
typealias NtfyAPIFactory = @Sendable (NtfyServerURL, NtfyCredentials?) -> any NtfyAPI

nonisolated extension NtfyClient: NtfyAPI {
    func events(topics: [String]) -> AsyncStream<NtfySubscription.Event> {
        NtfySubscription(client: self, topics: topics).events()
    }

    static let factory: NtfyAPIFactory = { server, credentials in
        NtfyClient(server: server, credentials: credentials)
    }
}

/// What a UI-test launch talks to instead of the network.
///
/// Every server answers, reports its typed address as its `base-url`, has
/// no cached messages, and connects its stream at once. That's enough for a
/// UI test to add a server and subscribe without depending on one existing.
nonisolated struct OfflineNtfyAPI: NtfyAPI {
    let server: NtfyServerURL

    static let factory: NtfyAPIFactory = { server, _ in OfflineNtfyAPI(server: server) }

    func poll(topics: [String], since: NtfySince) async throws -> [NtfyMessage] { [] }

    func config() async throws -> NtfyServerConfig? {
        NtfyServerConfig(baseURL: server.string)
    }

    func verifyCredentials() async throws {}

    func clear(topic: String, sequenceID: String) async throws {}

    func delete(topic: String, sequenceID: String) async throws {}

    func events(topics: [String]) -> AsyncStream<NtfySubscription.Event> {
        // Connected, then quiet until cancelled.
        AsyncStream { continuation in
            continuation.yield(.connected)
        }
    }
}
