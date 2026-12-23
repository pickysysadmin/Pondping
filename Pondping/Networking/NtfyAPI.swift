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
    /// Hands `receive` the answer a batch at a time (#114). See
    /// `NtfyClient.poll`.
    func poll(topics: [String], since: NtfySince, receive: @escaping NtfyPollReceiver) async throws -> NtfyPollEnd
    func config() async throws -> NtfyServerConfig?
    func verifyCredentials() async throws
    /// The signed-in account's saved topics (#79). See `NtfyClient.account`.
    func account() async throws -> NtfyAccount?
    /// A live subscription that reconnects by itself (`NtfySubscription`).
    func events(topics: [String]) -> AsyncStream<NtfySubscription.Event>
    /// Marks a sequence read on the server (#28). See `NtfyClient.clear`.
    func clear(topic: String, sequenceID: String) async throws
    /// Deletes a sequence on the server (#42). See `NtfyClient.delete`.
    func delete(topic: String, sequenceID: String) async throws
}

nonisolated extension NtfyAPI {
    /// Asks for a topic's newest message and keeps nothing. Throws if the
    /// server refuses, which is all the caller wants to know.
    func checkAccess(topic: String) async throws {
        _ = try await poll(topics: [topic], since: .latest) { _ in }
    }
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

    func poll(topics: [String], since: NtfySince, receive: @escaping NtfyPollReceiver) async throws -> NtfyPollEnd {
        try await receive(NtfyPollBatch(messages: []))
        return NtfyPollEnd()
    }

    func config() async throws -> NtfyServerConfig? {
        NtfyServerConfig(baseURL: server.string)
    }

    func verifyCredentials() async throws {}

    /// Signed in with no saved topics, unless the launch asks for an
    /// account (#79). Then it lists three topics on this server and one on
    /// another, which the import sheet must leave out. Credentials aren't
    /// checked: the sheet only asks a server that has them.
    func account() async throws -> NtfyAccount? {
        guard ProcessInfo.processInfo.arguments.contains(Self.accountArgument) else {
            return NtfyAccount(username: "reader", role: "user")
        }
        return NtfyAccount(username: "reader", role: "user", entries: [
            .init(baseURL: server.string, topic: "alerts", displayName: "Alerts"),
            .init(baseURL: server.string, topic: "backups"),
            .init(baseURL: "https://elsewhere.example.com", topic: "elsewhere"),
            .init(baseURL: server.string, topic: "deploys", displayName: "Deploys"),
        ])
    }

    /// Gives every server's account saved topics, for the import tests.
    static let accountArgument = "-PondpingUITestAccount"

    func clear(topic: String, sequenceID: String) async throws {}

    func delete(topic: String, sequenceID: String) async throws {}

    func events(topics: [String]) -> AsyncStream<NtfySubscription.Event> {
        // Connected, then quiet until cancelled.
        AsyncStream { continuation in
            continuation.yield(.connected)
        }
    }
}
