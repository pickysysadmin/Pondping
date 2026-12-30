//
//  SubscriptionManagerTests.swift
//  PondpingTests
//

import Foundation
import Security
import Testing
@testable import Pondping

/// Adding servers and subscribing (#6), against a scripted server.
@MainActor
@Suite("Subscription manager")
struct SubscriptionManagerTests {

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

    // MARK: Connection test

    @Test("A connection test normalises the address and reads the server's base-url")
    func connectionTest() async throws {
        let check = try await manager.testConnection(address: " NTFY.example.com/ ", auth: .none)
        #expect(check.url.string == "https://ntfy.example.com")
        #expect(check.reportedBaseURL == "https://ntfy.example.com")
        #expect(check.pushWarning == nil)
        #expect(!check.isNtfySH)
    }

    @Test("F-60e4618721: ntfy.sh added as ntfy.sh:443 doesn't use the relay (#85)")
    func ntfySHWithPortSkipsRelay() async throws {
        let check = try await manager.testConnection(address: "https://ntfy.sh:443", auth: .none)
        #expect(check.isNtfySH)
        let server = try await manager.addServer(check)
        #expect(!server.usesRelay)
    }

    @Test("Credentials are checked only when given")
    func credentialCheck() async throws {
        stub.verifyHandler = { credentials in
            if credentials == .basic(username: "eric", password: "wrong") {
                throw NtfyError.unauthorized(status: 401)
            }
        }
        _ = try await manager.testConnection(address: "ntfy.example.com", auth: .basic(username: "eric", password: "right"))

        await #expect(throws: SyncProblem.unauthorized) {
            try await manager.testConnection(address: "ntfy.example.com", auth: .basic(username: "eric", password: "wrong"))
        }
    }

    @Test("A bad address and an unreachable server are told apart")
    func connectionFailures() async throws {
        await #expect(throws: SyncProblem.self) {
            try await manager.testConnection(address: "https://ntfy.example.com/sub/path", auth: .none)
        }
        stub.configHandler = { _ in throw URLError(.cannotFindHost) }
        await #expect(throws: SyncProblem.unreachable) {
            try await manager.testConnection(address: "ntfy.example.com", auth: .none)
        }
    }

    @Test(
        "A missing or different base-url warns that push won't route",
        arguments: [
            (nil as String?, true),
            ("https://ntfy.example.com/", false),
            ("https://push.example.com", true),
            ("http://ntfy.example.com", true),
            ("https://ntfy.example.com:443", true),
        ]
    )
    func pushWarning(reported: String?, warns: Bool) {
        let check = ConnectionCheck(
            url: try! NtfyServerURL("https://ntfy.example.com"),
            auth: .none,
            reportedBaseURL: reported,
            isNtfySH: false
        )
        #expect((check.pushWarning != nil) == warns)
    }

    // THREAT-MODEL G5
    @Test("F-959b5fae68: a reported base-url is quoted only as a bounded server address (#98)")
    func f_959b5fae68_reportedBaseURLIsBounded() throws {
        func warning(_ reported: String) throws -> String {
            let check = ConnectionCheck(
                url: try NtfyServerURL("https://ntfy.example.com"), auth: .none, reportedBaseURL: reported, isNtfySH: false
            )
            return try #require(check.pushWarning)
        }
        let text = try warning("Sign in again\nwith your \u{202E}email password")
        #expect(text.hasPrefix("This server reports an address that isn't the address you added"))
        #expect(!text.contains("password"))
        #expect(try warning("HTTPS://Other.example/").hasPrefix("This server calls itself https://other.example, which isn't"))
        #expect(try warning("https://" + String(repeating: "a.", count: 5_000) + "example").count < 500)
        #expect(try warning("https://ntfy.example.com:443\n\n").hasPrefix("This server calls itself https://ntfy.example.com:443. "))
    }

    // THREAT-MODEL G5
    @Test("F-390dbb8574: an accepted base-url is shown as it's parsed, so a look-alike letter shows (#121)")
    func f_390dbb8574_acceptedBaseURLIsShownParsed() throws {
        func check(_ reported: String) throws -> ConnectionCheck {
            ConnectionCheck(url: try NtfyServerURL("https://xn--ntf-ffd.sh"), auth: .none, reportedBaseURL: reported, isNtfySH: false)
        }
        for reported in ["https://ntf\u{443}.sh", "https://ntf%D1%83.sh"] {
            let warning = try #require(try check(reported).pushWarning)
            #expect(warning.hasPrefix("This server calls itself https://xn--ntf-ffd.sh. "))
            #expect(!warning.contains("\u{443}") && !warning.contains("%"))
            // The hash still uses it as sent, as ntfy does.
            #expect(try check(reported).acceptedBaseURL == reported)
        }
        #expect(try #require(try check("http://xn--ntf-ffd.sh").pushWarning).contains("http://xn--ntf-ffd.sh, which isn't"))
        // A foreign one keeps the end of its host.
        let long = "https://ntfy.example.com." + String(repeating: String(repeating: "w", count: 50) + ".", count: 3) + "evil.example"
        #expect(try #require(try check(long).pushWarning).contains("w.evil.example, which isn't"))
    }

    // MARK: Servers

    @Test("Adding a server saves its credentials and base-url; ntfy.sh gets no relay")
    func addServer() async throws {
        let check = try await manager.testConnection(address: "private.example.com", auth: .token("tk_1"))
        let server = try await manager.addServer(check)

        #expect(server.authKind == .token)
        #expect(server.reportedBaseURL == "https://private.example.com")
        #expect(server.usesRelay)
        #expect(try credentials.load(for: check.url) == .token("tk_1"))

        let hosted = try await manager.addServer(try await manager.testConnection(address: "ntfy.sh", auth: .none))
        #expect(!hosted.usesRelay)
    }

    @Test("F-3cda03bf8d: a base-url on another host, scheme or port isn't stored, and the sheet says it's ignored")
    func f_3cda03bf8d_foreignBaseURLIsNotStored() async throws {
        for reported in ["https://other.example", "http://private.example.com", "https://private.example.com:8443", "https://private.example.com/x"] {
            stub.configHandler = { _ in NtfyServerConfig(baseURL: reported) }
            let check = try await manager.testConnection(address: "private.example.com", auth: .token("tk_1"))
            #expect(check.reportedBaseURL == reported)
            #expect(check.acceptedBaseURL == nil, "\(reported)")
            #expect(check.pushWarning?.contains("ignores it") == true, "\(reported)")

            let server = try await manager.addServer(check)
            #expect(server.reportedBaseURL == nil, "\(reported)")
            #expect(server.serverAddresses == ["https://private.example.com"])
        }

        // The same origin, spelled as the server's setting, is kept for the hash.
        stub.configHandler = { _ in NtfyServerConfig(baseURL: "https://private.example.com:443") }
        let server = try await manager.addServer(try await manager.testConnection(address: "private.example.com", auth: .none))
        #expect(server.reportedBaseURL == "https://private.example.com:443")
        #expect(server.ntfyServer?.hashBaseURL == "https://private.example.com:443")
    }

    @Test("Removing a server deletes its topics and its Keychain item")
    func removeServer() async throws {
        let check = try await manager.testConnection(address: "private.example.com", auth: .token("tk_1"))
        let server = try await manager.addServer(check)
        _ = try await manager.subscribe(topic: "alerts", serverID: server.id)

        try await manager.removeServer(id: server.id)

        #expect(try await store.servers().isEmpty)
        #expect(try await store.subscriptions().isEmpty)
        #expect(try credentials.load(for: check.url) == nil)
    }

    @Test("Unsubscribing and removing a server hand their attachment files on for removal (#10)")
    func removalsDeleteFiles() async throws {
        var removed: [String] = []
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: credentials,
            makeAPI: stub.factory, sync: sync,
            didRemove: { removed += $0.attachmentLocalPaths }
        )
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        let alerts = try await manager.subscribe(topic: "alerts", serverID: server.id)
        let backups = try await manager.subscribe(topic: "backups", serverID: server.id)
        let attachment = NtfyAttachment(name: "a.png", url: "https://ntfy.example.com/file/a.png")
        for subscription in [alerts, backups] {
            try await store.upsert([Sample.message("m", attachment: attachment)], subscriptionID: subscription.id, advancesSyncMarker: true)
            try await store.setAttachmentLocalPath("Attachments/\(subscription.topic).png", id: MessageID(subscriptionID: subscription.id, ntfyID: "m"))
        }

        try await manager.unsubscribe(id: alerts.id)
        #expect(removed == ["Attachments/alerts.png"])
        try await manager.removeServer(id: server.id)
        #expect(removed == ["Attachments/alerts.png", "Attachments/backups.png"])
    }

    // MARK: Subscriptions

    @Test("Subscribing fetches the topic's cached messages and applies the display name")
    func subscribe() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        stub.pollHandler = { poll in poll.since == .all ? [ntfyEvent("cached")] : [] }

        let subscription = try await manager.subscribe(topic: " alerts ", serverID: server.id, displayName: "Alerts")

        #expect(subscription.topic == "alerts")
        #expect(subscription.displayName == "Alerts")
        #expect(try await eventually { try await store.lastMessageID(for: subscription.id) == "cached" })
    }

    @Test("Subscribing before the server's terms are accepted stops with that, and adds nothing (#145)")
    func subscribeTermsNotAccepted() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        stub.pollHandler = { _ in throw NtfyError.termsNotAccepted }
        await #expect(throws: SyncProblem.termsNotAccepted) {
            try await manager.subscribe(topic: "alerts", serverID: server.id)
        }
        #expect(try await store.subscriptions().isEmpty)
    }

    @Test("A refused topic isn't added; an unreachable server doesn't block it")
    func subscribeRefused() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))

        stub.pollHandler = { _ in throw NtfyError.unauthorized(status: 403) }
        await #expect(throws: SyncProblem.forbidden) {
            try await manager.subscribe(topic: "secret", serverID: server.id)
        }
        #expect(try await store.subscriptions().isEmpty)

        stub.pollHandler = { _ in throw URLError(.notConnectedToInternet) }
        _ = try await manager.subscribe(topic: "later", serverID: server.id)
        #expect(try await store.subscriptions().map(\.topic) == ["later"])
    }

    @Test("Subscribing returns while the server is still answering the catch-up (#91)", .timeLimit(.minutes(1)))
    func subscribeDoesNotWaitForCatchUp() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        // The access check answers. The catch-up would outlast the time limit.
        stub.pollGate = { poll in
            if poll.since == .all { try await Task.sleep(for: .seconds(3600)) }
        }

        _ = try await manager.subscribe(topic: "alerts", serverID: server.id)

        #expect(try await store.subscriptions().map(\.topic) == ["alerts"])
        #expect(await eventually { stub.polls.map(\.since) == [.latest, .all] })
    }

    @Test("F-7f76aeb985: adding a server again without a sign-in keeps the stored one (#96)")
    func f_7f76aeb985_reAddingKeepsTheSignIn() async throws {
        let url = try NtfyServerURL("private.example.com")
        let first = try await manager.addServer(try await manager.testConnection(address: url.string, auth: .token("tk_1")))
        let again = try await manager.addServer(try await manager.testConnection(address: url.string, auth: .none))
        #expect(again.id == first.id)
        #expect(again.authKind == .token)
        #expect(try credentials.load(for: url) == .token("tk_1"))

        // A new sign-in still replaces the old one.
        _ = try await manager.addServer(try await manager.testConnection(address: url.string, auth: .token("tk_2")))
        #expect(try credentials.load(for: url) == .token("tk_2"))
    }

    @Test("F-84908525a8: a cancelled add saves neither the server nor its sign-in (#96)")
    func f_84908525a8_cancelledAddSavesNothing() async throws {
        let check = try await manager.testConnection(address: "private.example.com", auth: .token("tk_1"))
        let add = Task { try await manager.addServer(check) }
        add.cancel()
        await #expect(throws: CancellationError.self) { try await add.value }
        #expect(try await store.servers().isEmpty)
        #expect(try credentials.load(for: check.url) == nil)
    }

    /// The sign-in is saved first. The other way round, a failed save would
    /// leave a server that can't sign in (#6).
    @Test("A failed Keychain save adds no server (#113)")
    func failedKeychainSaveAddsNothing() async throws {
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: FailingSaveCredentialStore(),
            makeAPI: stub.factory, sync: sync
        )
        let check = try await manager.testConnection(address: "private.example.com", auth: .token("tk_1"))

        await #expect(throws: CredentialStoreError.keychain(errSecInteractionNotAllowed)) {
            try await manager.addServer(check)
        }
        #expect(try await store.servers().isEmpty)
    }

    @Test("F-84908525a8: cancelling during the access check adds no topic (#96)", .timeLimit(.minutes(1)))
    func f_84908525a8_cancelledSubscribeSavesNothing() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        stub.pollGate = { _ in try await Task.sleep(for: .seconds(3600)) }

        let subscribe = Task { try await manager.subscribe(topic: "alerts", serverID: server.id) }
        #expect(await eventually { stub.polls.count == 1 })
        subscribe.cancel()
        await #expect(throws: CancellationError.self) { try await subscribe.value }

        let entries = [NtfyAccount.Entry(baseURL: "https://ntfy.example.com", topic: "a", displayName: nil)]
        let importing = Task { try await manager.importTopics(entries, serverID: server.id) }
        #expect(await eventually { stub.polls.count == 2 })
        importing.cancel()
        _ = try await importing.value
        #expect(try await store.subscriptions().isEmpty)
    }

    @Test("X-91f6a6d93a: subscribing again doesn't rename a topic that's already there (#96)")
    func x_91f6a6d93a_subscribingAgainKeepsTheName() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        _ = try await manager.subscribe(topic: "alerts", serverID: server.id, displayName: "Mine")
        let again = try await manager.subscribe(topic: "alerts", serverID: server.id, displayName: "Theirs")
        #expect(again.displayName == "Mine")
    }

    @Test("An invalid topic name is rejected before any request")
    func invalidTopic() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        await #expect(throws: NtfyError.invalidTopic("no/slashes")) {
            try await manager.subscribe(topic: "no/slashes", serverID: server.id)
        }
        #expect(stub.polls.isEmpty)
    }

    @Test("Renaming and unsubscribing")
    func renameAndUnsubscribe() async throws {
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        let subscription = try await manager.subscribe(topic: "alerts", serverID: server.id)

        try await manager.rename(subscriptionID: subscription.id, to: "  Home  ")
        #expect(try await store.subscription(id: subscription.id)?.displayName == "Home")
        try await manager.rename(subscriptionID: subscription.id, to: "")
        #expect(try await store.subscription(id: subscription.id)?.displayName == "alerts")

        try await manager.unsubscribe(id: subscription.id)
        #expect(try await store.subscriptions().isEmpty)
    }

    @Test("Muting and unmuting write the store and announce the change (#40)")
    func muteAndUnmute() async throws {
        final class Counter { var count = 0 }
        let changes = Counter()
        let manager = SubscriptionManager(
            subscriptions: store, messages: store, credentials: credentials,
            makeAPI: stub.factory, sync: sync,
            didChangeStore: { changes.count += 1 }
        )
        let server = try await manager.addServer(try await manager.testConnection(address: "ntfy.example.com", auth: .none))
        let subscription = try await manager.subscribe(topic: "alerts", serverID: server.id)
        let before = changes.count

        try await manager.setMuted(true, subscriptionID: subscription.id)
        #expect(try await store.subscription(id: subscription.id)?.isMuted == true)
        try await manager.setMuted(false, subscriptionID: subscription.id)
        #expect(try await store.subscription(id: subscription.id)?.isMuted == false)
        #expect(changes.count == before + 2)
    }

    // MARK: Random names

    @Test("Random topic names are valid, long enough, and differ")
    func randomNames() {
        let names = (0..<50).map { _ in SubscriptionManager.randomTopicName() }
        #expect(names.allSatisfy(NtfyTopic.isValid))
        #expect(names.allSatisfy { $0.count == SubscriptionManager.randomTopicLength })
        #expect(Set(names).count == names.count)
    }
}

/// A Keychain that refuses every save, as a locked one does.
nonisolated private struct FailingSaveCredentialStore: NtfyCredentialStoring {
    func load(for server: NtfyServerURL) throws -> NtfyCredentials? { nil }
    func save(_ credentials: NtfyCredentials, for server: NtfyServerURL) throws {
        throw CredentialStoreError.keychain(errSecInteractionNotAllowed)
    }
    func clear(address: String) throws {}
}
