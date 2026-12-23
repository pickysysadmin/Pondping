//
//  AccountImportTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Importing the topics saved in a server's ntfy account (#79): decoding a
/// hostile answer, keeping only the added origin's topics, and subscribing
/// only to what the reader picked.
@MainActor
@Suite("Account import")
struct AccountImportTests {

    let store: SwiftDataStore
    let stub = StubNtfyAPI()
    let credentials = EphemeralCredentialStore()
    let sync: SyncEngine
    let manager: SubscriptionManager

    init() throws {
        store = try makeTestStore()
        sync = SyncEngine(subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory)
        manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: credentials,
            makeAPI: stub.factory, sync: sync
        )
    }

    private let server = try! NtfyServerURL("https://ntfy.example.com")

    private func decode(_ json: String) throws -> NtfyAccount {
        try JSONDecoder().decode(NtfyAccount.self, from: Data(json.utf8))
    }

    // MARK: Decoding

    @Test("An account's subscriptions decode, with a null display name as none")
    func decodesSubscriptions() throws {
        let account = try decode("""
            {"username":"eric","role":"user","sync_topic":"st_x","subscriptions":[
              {"base_url":"https://ntfy.example.com","topic":"alerts","display_name":"Alerts"},
              {"base_url":"https://ntfy.example.com","topic":"backups","display_name":null},
              {"base_url":"https://ntfy.example.com","topic":"deploys"}
            ]}
            """)
        #expect(account.isSignedIn)
        #expect(account.entries.map(\.topic) == ["alerts", "backups", "deploys"])
        #expect(account.entries.map(\.displayName) == ["Alerts", nil, nil])
    }

    @Test("An empty account leaves the key out, and has nothing to import")
    func emptyAccount() throws {
        let account = try decode(#"{"username":"eric","role":"user"}"#)
        #expect(account.isSignedIn)
        #expect(account.entries.isEmpty)
        #expect(account.topics(on: server).topics.isEmpty)
    }

    @Test("An anonymous answer is a 200 but not a sign-in, so nothing is offered")
    func anonymous() throws {
        let anonymous = try decode("""
            {"username":"*","role":"anonymous","subscriptions":[{"base_url":"https://ntfy.example.com","topic":"alerts"}]}
            """)
        #expect(!anonymous.isSignedIn)
        #expect(anonymous.topics(on: server).topics.isEmpty)
        #expect(!(try decode(#"{"username":"eric"}"#)).isSignedIn, "no role isn't a sign-in either")
    }

    @Test("A broken entry is skipped, not the whole list; a list that isn't one is empty")
    func lossyEntries() throws {
        let account = try decode("""
            {"role":"user","subscriptions":[
              {"base_url":"https://ntfy.example.com","topic":"alerts"},
              {"base_url":42,"topic":"numbers"},
              "not an object",
              {"topic":"no-base-url"},
              {"base_url":"https://ntfy.example.com","topic":"\(String(repeating: "a", count: 65))"},
              {"base_url":"https://ntfy.example.com","topic":"backups","display_name":7}
            ]}
            """)
        #expect(account.entries.map(\.topic) == ["alerts", "backups"])
        #expect(account.entries.last?.displayName == nil, "a display name that isn't a string is none")

        #expect(try decode(#"{"role":"user","subscriptions":{"a":1}}"#).entries.isEmpty)
        #expect(try decode(#"{"role":"user","subscriptions":null}"#).entries.isEmpty)
        #expect(throws: (any Error).self) { try decode("[]") }
    }

    @Test("An oversized list is capped")
    func capped() throws {
        let entries = (0..<(NtfyAccount.maxEntries + 50))
            .map { #"{"base_url":"https://ntfy.example.com","topic":"t\#($0)"}"# }
            .joined(separator: ",")
        let account = try decode(#"{"role":"user","subscriptions":[\#(entries)]}"#)
        #expect(account.entries.count == NtfyAccount.maxEntries)
        #expect(account.topics(on: server).topics.count == NtfyAccount.maxEntries)
        #expect(NtfyAccount(role: "user", entries: Array(repeating: .init(baseURL: "x", topic: "y"), count: 600)).entries.count
                == NtfyAccount.maxEntries)
    }

    /// `ForeignName("…")` with a literal is Swift's literal initializer.
    private func clean(_ raw: String) -> String? { ForeignName(raw)?.text }

    @Test("A display name is put on one line, trimmed and cut")
    func boundedName() {
        #expect(clean("  Line one\nline\u{0}two\r\n ") == "Line one line two")
        #expect(clean("   ") == nil)
        #expect(clean(String(repeating: "é", count: 1000))?.count == ForeignName.maxLength)
        #expect(clean("👨‍👩‍👧 Family") == "👨‍👩‍👧 Family", "a joiner isn't a control character")
    }

    /// Found in #86: any number of combining marks is one `Character`, so the
    /// cut at 128 characters alone let a name of any size through.
    @Test("F-af8100944a: a display name of one endless character is cut too")
    func boundedNameCombiningMarks() throws {
        let stacked = "a" + String(repeating: "\u{301}", count: 100_000)
        #expect(stacked.count == 1)
        let name = try #require(ForeignName(stacked)?.text)
        #expect(name.unicodeScalars.count == ForeignName.maxScalars)
        let families = String(repeating: "👨‍👩‍👧‍👦", count: ForeignName.maxLength)
        #expect(clean(families) == families, "a full-length name of joined emoji is kept whole")
    }

    // MARK: The added origin

    // THREAT-MODEL I28
    @Test(
        "Only entries on the added origin are kept; another host, scheme or port is left out",
        arguments: [
            ("https://ntfy.example.com", true),
            ("https://ntfy.example.com/", true),
            ("https://NTFY.example.com:443", true),
            ("https://ntfy.example.com.", true),
            ("http://ntfy.example.com", false),
            ("https://ntfy.example.com:8443", false),
            ("https://evil.example", false),
            ("https://ntfy.example.com/sub", false),
            ("ntfy.example.com", false),
            ("", false),
        ]
    )
    func addedOriginOnly(baseURL: String, kept: Bool) {
        let account = NtfyAccount(role: "user", entries: [.init(baseURL: baseURL, topic: "alerts")])
        let (topics, elsewhere) = account.topics(on: server)
        #expect(topics.count == (kept ? 1 : 0), "\(baseURL)")
        #expect(elsewhere == (kept ? 0 : 1), "\(baseURL)")
    }

    @Test("Invalid and repeated topics are dropped, and the first name given is kept")
    func invalidAndRepeated() {
        let account = NtfyAccount(role: "user", entries: [
            .init(baseURL: server.string, topic: "alerts", displayName: "First"),
            .init(baseURL: server.string, topic: "a/b"),
            .init(baseURL: server.string, topic: "alerts", displayName: "Second"),
            .init(baseURL: server.string, topic: "../x"),
        ])
        let topics = account.topics(on: server).topics
        #expect(topics == [.init(baseURL: server.string, topic: "alerts", displayName: "First")])
    }

    // MARK: Manager

    private func addServer(auth: ServerAuthInput = .token("tk_1")) async throws -> ServerSnapshot {
        try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: auth))
    }

    @Test("A server without a sign-in isn't asked for an account")
    func noSignInNoRequest() async throws {
        let server = try await addServer(auth: .none)
        stub.accountHandler = { _, _ in
            Issue.record("asked for the account of a server without a sign-in")
            return nil
        }
        #expect(try await manager.accountImport(serverID: server.id) == .none)
    }

    @Test("The import offers the added origin's topics this device lacks, and counts the rest")
    func offered() async throws {
        let server = try await addServer()
        _ = try await manager.subscribe(topic: "backups", serverID: server.id)
        stub.accountHandler = { _, credentials in
            #expect(credentials == .token("tk_1"), "the server's own credentials")
            return NtfyAccount(role: "user", entries: [
                .init(baseURL: "https://ntfy.example.com", topic: "alerts", displayName: "Alerts"),
                .init(baseURL: "https://ntfy.example.com", topic: "backups"),
                .init(baseURL: "https://ntfy.sh", topic: "elsewhere"),
                .init(baseURL: "https://ntfy.example.com", topic: "deploys"),
            ])
        }

        let found = try await manager.accountImport(serverID: server.id)
        #expect(found.topics.map(\.topic) == ["alerts", "deploys"])
        #expect(found.alreadyHere == 1)
        #expect(found.elsewhere == 1)
        #expect(try await store.servers().count == 1, "an account entry never adds a server")
    }

    @Test("A refused account read is the reader's problem to see")
    func refused() async throws {
        let server = try await addServer()
        stub.accountHandler = { _, _ in throw NtfyError.unauthorized(status: 401) }
        await #expect(throws: SyncProblem.unauthorized) {
            try await manager.accountImport(serverID: server.id)
        }
    }

    @Test("Importing subscribes to what was picked, with names, and reports a refused topic")
    func importsPicked() async throws {
        let server = try await addServer()
        stub.pollHandler = { poll in
            if poll.topics == ["secret"] { throw NtfyError.unauthorized(status: 403) }
            return []
        }
        await sync.startLive()

        let failures = try await manager.importTopics([
            .init(baseURL: server.baseURL, topic: "alerts", displayName: "Alerts"),
            .init(baseURL: server.baseURL, topic: "secret"),
            .init(baseURL: server.baseURL, topic: "deploys"),
        ], serverID: server.id)

        #expect(failures == [ImportFailure(topic: "secret", problem: .forbidden)])
        let subscribed = try await store.subscriptions()
        #expect(subscribed.map(\.topic).sorted() == ["alerts", "deploys"])
        #expect(subscribed.first { $0.topic == "alerts" }?.customDisplayName == "Alerts")
        #expect(subscribed.first { $0.topic == "deploys" }?.customDisplayName == nil)
        #expect(await eventually { stub.streams.last?.topics.sorted() == ["alerts", "deploys"] },
                "the server's stream carries both topics")
    }

    private func entries(_ topics: [String]) -> [NtfyAccount.Entry] {
        topics.map { .init(baseURL: server.string, topic: $0) }
    }

    private var checkedTopics: [[String]] {
        stub.polls.filter { $0.since == .latest }.map(\.topics)
    }

    @Test("An import from a server that never finishes its answers waits one deadline, not one a topic (#91)",
          .timeLimit(.minutes(1)))
    func slowServerImport() async throws {
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: credentials,
            makeAPI: stub.factory, sync: sync, importCheckDeadline: .milliseconds(300)
        )
        let server = try await addServer()
        // The first check answers, so the deadline has to cover them all.
        stub.pollGate = { poll in
            if poll.topics != ["a"] { try await Task.sleep(for: .seconds(3600)) }
        }

        let failures = try await manager.importTopics(entries(["a", "b", "c", "d"]), serverID: server.id)

        #expect(failures.isEmpty)
        #expect(try await store.subscriptions().map(\.topic).sorted() == ["a", "b", "c", "d"])
        #expect(checkedTopics == [["a"], ["b"]], "the rest are added unchecked")
    }

    @Test("An import stops checking at the first topic that can't reach the server (#91)")
    func unreachableServerImport() async throws {
        let server = try await addServer()
        stub.pollHandler = { _ in throw URLError(.timedOut) }

        let failures = try await manager.importTopics(entries(["a", "b", "c"]), serverID: server.id)

        #expect(failures.isEmpty)
        #expect(try await store.subscriptions().count == 3)
        #expect(checkedTopics == [["a"]])
    }

    @Test("A topic the server fails with an error doesn't stop the other checks (#91)")
    func serverErrorKeepsChecking() async throws {
        let server = try await addServer()
        stub.pollHandler = { poll in
            if poll.topics == ["secret"] { throw NtfyError.unauthorized(status: 403) }
            throw NtfyError.httpFailure(status: 500)
        }

        let failures = try await manager.importTopics(entries(["a", "secret"]), serverID: server.id)

        #expect(failures == [ImportFailure(topic: "secret", problem: .forbidden)])
        #expect(try await store.subscriptions().map(\.topic) == ["a"])
    }
}
