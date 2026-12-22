//
//  NtfyLinkTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Topic links (#14): the `ntfy://` format the ntfy Android app opens, and
/// the `https://` and `http://` web addresses a reader can paste.
@Suite("Topic links")
struct NtfyLinkTests {

    // MARK: ntfy://, as the Android app reads it

    // THREAT-MODEL I21
    /// The rows of the docs' table at docs.ntfy.sh/subscribe/phone, plus
    /// the port rule from Android's `extractBaseUrl`.
    @Test(
        "ntfy:// links give the server and topic the Android app gives",
        arguments: [
            ("ntfy://ntfy.sh/mytopic", "https://ntfy.sh", "mytopic", nil as String?),
            ("ntfy://ntfy.sh/mytopic?display=My+Topic", "https://ntfy.sh", "mytopic", "My Topic"),
            ("ntfy://example.com/mytopic?secure=false", "http://example.com", "mytopic", nil),
            ("ntfy://example.com/mytopic?secure=0", "http://example.com", "mytopic", nil),
            ("ntfy://example.com/mytopic?secure=true", "https://example.com", "mytopic", nil),
            ("ntfy://example.com:8080/mytopic", "https://example.com:8080", "mytopic", nil),
            ("ntfy://example.com:443/mytopic", "https://example.com", "mytopic", nil),
            ("ntfy://example.com:80/mytopic?secure=false", "http://example.com", "mytopic", nil),
            ("ntfy://example.com:80/mytopic", "https://example.com:80", "mytopic", nil),
            ("NTFY://Example.COM/MyTopic", "https://example.com", "MyTopic", nil),
            ("ntfy://example.com/mytopic/", "https://example.com", "mytopic", nil),
            ("ntfy://example.com/mytopic?display=%F0%9F%90%B8%20Pond", "https://example.com", "mytopic", "🐸 Pond"),
            ("ntfy://example.com/mytopic?display=+++", "https://example.com", "mytopic", nil),
            ("ntfy://example.com/mytopic?unknown=1", "https://example.com", "mytopic", nil),
            ("ntfy://[::1]:8080/mytopic?secure=false", "http://[::1]:8080", "mytopic", nil),
        ]
    )
    func ntfyLinks(link: String, server: String, topic: String, displayName: String?) throws {
        let parsed = try NtfyLink(parsing: link)
        #expect(parsed.server.string == server)
        #expect(parsed.topic == topic)
        #expect(parsed.displayName == displayName)
    }

    @Test("A URL from the system parses as its text does")
    func fromURL() throws {
        let url = try #require(URL(string: "ntfy://ntfy.example.com/alerts-9x?display=Alerts"))
        #expect(try NtfyLink(url) == NtfyLink(server: try NtfyServerURL("https://ntfy.example.com"), topic: "alerts-9x", displayName: "Alerts"))
    }

    // THREAT-MODEL I21
    /// F-af8100944a (#86): the name was only trimmed, so a link could store
    /// one of any length, or one with newlines that a single-line field
    /// doesn't show.
    @Test("F-af8100944a: a link's display name is bounded as an account's is")
    func displayNameIsBounded() throws {
        func name(_ display: String) throws -> String? {
            try NtfyLink(parsing: "ntfy://example.com/mytopic?display=" + display).displayName
        }
        #expect(try name("%20Line%20one%0Aline%00two%0D%0A") == "Line one line two")
        #expect(try name("%00%0A%00") == nil, "nothing left is no name")
        #expect(try name(String(repeating: "a", count: 100_000)) == String(repeating: "a", count: NtfyAccount.maxDisplayNameLength))
        let pasted = try NtfyLink(parsing: "https://example.com/mytopic?display=One%0ATwo")
        #expect(pasted.displayName == "One Two", "a pasted web address takes the same path")
    }

    // MARK: Pasted web addresses

    // THREAT-MODEL I21
    @Test(
        "https:// and http:// topic addresses keep their scheme and port",
        arguments: [
            ("https://ntfy.example.com/backups", "https://ntfy.example.com", "backups"),
            ("http://192.168.1.5:8080/backups", "http://192.168.1.5:8080", "backups"),
            ("https://ntfy.example.com:443/backups", "https://ntfy.example.com:443", "backups"),
            ("  https://ntfy.example.com/backups/\n", "https://ntfy.example.com", "backups"),
            ("HTTPS://NTFY.example.com/backups", "https://ntfy.example.com", "backups"),
        ]
    )
    func webLinks(link: String, server: String, topic: String) throws {
        let parsed = try NtfyLink(parsing: link)
        #expect(parsed.server.string == server)
        #expect(parsed.topic == topic)
        #expect(parsed.displayName == nil)
    }

    // MARK: Refusals

    // THREAT-MODEL I21
    @Test(
        "Anything that isn't one topic on a host is refused",
        arguments: [
            ("", NtfyLinkError.notALink),
            ("mytopic", .notALink),
            ("ntfy.example.com/mytopic", .notALink),
            ("not a link at all", .notALink),
            ("ntfy:///mytopic", .notALink),
            ("ntfy://user:pass@example.com/mytopic", .notALink),
            ("ntfy://user@example.com/mytopic", .notALink),
            ("https://example.com/mytopic#top", .notALink),
            ("ftp://example.com/mytopic", .unsupportedScheme("ftp")),
            ("mailto:someone@example.com", .notALink),
            ("file://localhost/mytopic", .unsupportedScheme("file")),
            ("ntfy://example.com", .noTopic),
            ("ntfy://example.com/", .noTopic),
            ("https://example.com", .noTopic),
            ("ntfy://example.com/prefix/mytopic", .notOneTopic),
            ("https://example.com/mytopic/json", .notOneTopic),
            ("ntfy://example.com/alerts%2Furgent", .invalidTopic("alerts/urgent")),
            ("ntfy://example.com/my.topic", .invalidTopic("my.topic")),
            ("ntfy://example.com/my%20topic", .invalidTopic("my topic")),
            ("https://example.com/" + String(repeating: "a", count: 65), .invalidTopic(String(repeating: "a", count: 65))),
            ("https://ntfy.sh/app", .invalidTopic("app")),
            ("https://ntfy.sh/V1", .invalidTopic("V1")),
            ("https://ntfy.sh/docs/", .invalidTopic("docs")),
        ]
    )
    func refusals(link: String, error: NtfyLinkError) {
        #expect(throws: error) { try NtfyLink(parsing: link) }
    }

    // THREAT-MODEL G5
    @Test("F-4a91a1f4bb: a refused topic or scheme is quoted on one line, bounded and without overrides (#98)")
    func f_4a91a1f4bb_refusedPartIsBounded() {
        #expect(throws: NtfyLinkError.invalidTopic("Long text x")) {
            try NtfyLink(parsing: "ntfy://ntfy.example.com/Long%20text%0A%E2%80%AEx")
        }
        let long = String(repeating: "a", count: 5_000)
        let cut = String(repeating: "a", count: NtfyAccount.maxDisplayNameLength)
        #expect(throws: NtfyLinkError.invalidTopic(cut)) { try NtfyLink(parsing: "ntfy://ntfy.example.com/" + long) }
        #expect(throws: NtfyLinkError.unsupportedScheme(cut)) { try NtfyLink(parsing: long + "://ntfy.example.com/x") }
        #expect(throws: NtfyLinkError.invalidTopic("%0A")) { try NtfyLink(parsing: "ntfy://ntfy.example.com/%0A") }
    }

    @Test("Every refusal has a message to show")
    func messages() {
        let errors: [NtfyLinkError] = [.notALink, .unsupportedScheme("ftp"), .noTopic, .notOneTopic, .invalidTopic("a.b")]
        for error in errors {
            #expect(!error.message.isEmpty)
        }
    }

    // MARK: Where a link goes

    @Test("A link opens a subscribed topic, or a sheet when it isn't subscribed")
    func destination() async throws {
        let store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let other = try await store.addServer(try NtfyServerURL("https://ntfy.example.com:8443"), authKind: .none, usesRelay: true)
        let subscribed = try await store.addSubscription(topic: "backups", serverID: server.id)
        _ = try await store.addSubscription(topic: "elsewhere", serverID: other.id)
        let servers = try await store.servers()
        let subscriptions = try await store.subscriptions()

        func resolve(_ text: String) throws -> LinkDestination {
            LinkDestination.resolve(try NtfyLink(parsing: text), servers: servers, subscriptions: subscriptions)
        }

        #expect(try resolve("ntfy://NTFY.example.com/backups") == .topic(subscriptionID: subscribed.id))
        #expect(try resolve("https://ntfy.example.com/backups") == .topic(subscriptionID: subscribed.id))
        // Topic names are case-sensitive in ntfy.
        #expect(try resolve("ntfy://ntfy.example.com/Backups") == .subscribe(serverID: server.id))
        #expect(try resolve("ntfy://ntfy.example.com/elsewhere") == .subscribe(serverID: server.id))
        // The port tells the two servers apart.
        #expect(try resolve("ntfy://ntfy.example.com:8443/backups") == .subscribe(serverID: other.id))
        // http:// isn't the https:// server.
        #expect(try resolve("ntfy://ntfy.example.com/backups?secure=false") == .addServer)
        #expect(try resolve("ntfy://push.example.com/backups") == .addServer)
    }
}

/// The topic check Add Server runs when it was opened from a link (#14).
@MainActor
@Suite("Topic access check")
struct TopicAccessCheckTests {

    let stub = StubNtfyAPI()
    let manager: SubscriptionManager

    init() throws {
        let store = try makeTestStore()
        let credentials = EphemeralCredentialStore()
        let sync = SyncEngine(subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory)
        manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: credentials,
            makeAPI: stub.factory, sync: sync
        )
    }

    private func check(_ auth: ServerAuthInput) throws -> ConnectionCheck {
        ConnectionCheck(url: try NtfyServerURL("https://ntfy.example.com"), auth: auth, reportedBaseURL: nil, isNtfySH: false)
    }

    @Test("A topic that refuses the sign-in stops the add, with the reason")
    func refused() async throws {
        stub.pollHandler = { _ in throw NtfyError.unauthorized(status: 401) }
        await #expect(throws: SyncProblem.unauthorized) {
            try await manager.checkAccess(to: "private", with: try check(.none))
        }
        stub.pollHandler = { _ in throw NtfyError.unauthorized(status: 403) }
        await #expect(throws: SyncProblem.forbidden) {
            try await manager.checkAccess(to: "private", with: try check(.token("tk_x")))
        }
    }

    @Test("The check reads the topic with the sign-in being added, and lets a network failure through")
    func passes() async throws {
        try await manager.checkAccess(to: "open", with: try check(.token("tk_x")))
        #expect(stub.polls.map(\.topics) == [["open"]])
        #expect(stub.credentialsSeen.last == .token("tk_x"))

        stub.pollHandler = { _ in throw URLError(.notConnectedToInternet) }
        try await manager.checkAccess(to: "open", with: try check(.none))
    }
}
