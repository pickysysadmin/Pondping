//
//  WebOriginTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

/// The one comparison of web addresses, and the one way to show where one goes
/// (#121). Findings are from the fifth audit.
@Suite("Web origin")
struct WebOriginTests {

    /// Too large for `Int`. URLSession connects to 65535 for it, checked
    /// against a real listener on macOS 27.3.
    nonisolated static let hugePort = "99999999999999999999"
    nonisolated static let unreadablePorts = [hugePort, "0", "65536", "65979", "80000", "000443"]

    private static func same(_ a: String, _ b: String) -> Bool {
        WebOrigin(a)?.isSame(as: WebOrigin(b)) ?? false
    }

    // MARK: Reading

    /// If this ever fails, Foundation has changed and `portText` may be able
    /// to go.
    @Test("Foundation gives no port both when there's none and when it can't be read")
    func foundationsPort() throws {
        let huge = try #require(URL(string: "https://h.example:\(Self.hugePort)/file/x"))
        #expect(huge.port == nil)
        #expect(URLComponents(string: huge.absoluteString)?.portText == Self.hugePort)
        #expect(URLComponents(string: "https://h.example/")?.portText == nil)
        #expect(URLComponents(string: "https://[::1]:\(Self.hugePort)/")?.portText == Self.hugePort)
    }

    // THREAT-MODEL I15a
    @Test("An address with an unclear part has no origin", arguments: unreadablePorts.map { "https://h.example:\($0)/x" } + [
        "https://[::1]:99999999999999999999/", "https://user@h.example:99999999999999999999/",
        "https://h..example/", "https://.h.example/", "https://h.example../", "https://./", "https:///x", "https:/x",
        "https://h%2Eexample/", "https://a%0Ab.example/", "https://a%40b.example/", "https://a%3A443/", "https://[fe80::1%25en0%0A]/",
        "https://" + String(repeating: "a.", count: 127) + "example/",
        "ftp://h.example/", "ntfy://h.example/t", "mailto:a@h.example", "h.example", "",
    ])
    func unclear(address: String) {
        #expect(WebOrigin(address) == nil)
        // Not even with itself: nil equals nil, `isSame(as:)` doesn't.
        #expect(!Self.same(address, address))
        #expect(WebOrigin("https://h.example")?.isSame(as: WebOrigin(address)) == false)
    }

    @Test("Spellings of one origin are the same", arguments: [
        "https://h.example", "HTTPS://H.Example/x?y#z", "https://h.example:443/", "https://h.example:/", "https://h.example:0443",
        "https://h.example./", "https://h.example.:443", "https://user:pw@h.example/",
    ])
    func sameOrigin(address: String) {
        #expect(Self.same(address, "https://h.example"))
        #expect(Self.same("https://h.example", address))
    }

    @Test("Other origins aren't", arguments: [
        "http://h.example", "https://h.example:80", "https://h.example:8443", "https://h.example:65535", "http://h.example:443",
        "https://a.h.example", "https://h.example.evil.example", "https://h.example@evil.example/", "https://h.example\\@evil.example/",
        "https://[::1]/",
    ])
    func otherOrigin(address: String) {
        #expect(!Self.same(address, "https://h.example"))
        #expect(!Self.same("https://h.example", address))
    }

    @Test("IPv6, zones, international names and http's default port")
    func otherForms() {
        #expect(Self.same("http://[::1]:80/x", "http://[::1]"))
        #expect(Self.same("https://[FE80::1%25en0]:443", "https://[fe80::1%25en0]"))
        #expect(!Self.same("https://[fe80::1%25en0]", "https://[fe80::1%25en1]"))
        #expect(!Self.same("https://[::1]", "https://[::2]"))
        #expect(Self.same("https://b\u{FC}cher.example/", "https://xn--bcher-kva.example"))
        #expect(!Self.same("https://ntf\u{443}.sh", "https://ntfy.sh"))
        #expect(WebOrigin("https://ntfy.sh.:8443")?.isNtfySH == true)
        #expect(WebOrigin("https://ntf\u{443}.sh")?.isNtfySH == false)
        #expect(!Self.same("http://h.example:443", "https://h.example:443"))
    }

    // MARK: Showing

    // THREAT-MODEL G5
    @Test("Shown with http and the port when they aren't the usual ones", arguments: [
        ("https://H.example/path", "h.example"),
        ("https://h.example:443", "h.example"),
        ("https://h.example:8443/x", "h.example:8443"),
        ("http://nas.local/x", "http://nas.local"),
        ("http://nas.local:8123/api", "http://nas.local:8123"),
        ("https://user:pw@h.example/", "h.example"),
        ("https://ntf\u{443}.sh/", "xn--ntf-ffd.sh"),
        ("http://[::1]:2586", "http://[::1]:2586"),
        // No origin, so as it's written, never as the usual port.
        ("https://h.example:99999999999999999999/", "h.example:99999…"),
        ("https://h.example:80000/", "h.example:80000"),
        ("http://nas.local%0A.evil.example/", "http://nas.local%0A.evil.example"),
        ("shortcuts://run/x", "run"),
    ])
    func shown(address: String, expected: String) throws {
        let url = try #require(URL(string: address))
        #expect(url.shownDestination == expected)
        if let origin = WebOrigin(url) { #expect(origin.shown == expected) }
    }

    // THREAT-MODEL G5
    @Test("X-fbc5a0268c: a long host loses its beginning, never its end", arguments: [
        ("https", ""), ("http", ":8443"), ("https", ":99999999999999999999"),
    ])
    func x_fbc5a0268c_longHostKeepsItsEnd(scheme: String, port: String) throws {
        let host = "ntfy.example.com." + String(repeating: String(repeating: "w", count: 50) + ".", count: 3) + "evil.example"
        let shown = try #require(URL(string: "\(scheme)://\(host)\(port)/t")?.shownDestination)
        #expect(!shown.contains("ntfy.example.com"))
        #expect(shown.contains("w.evil.example"))
        #expect(shown.count <= WebOrigin.maxShownHost + 20)
    }

    // THREAT-MODEL G5
    /// `ntfy.pond.example:8443` wrapped as `:844` and `3`, which reads as port
    /// 844 (#134).
    @Test("A drawn address can wrap before its port, and nowhere else the app adds", arguments: [
        ("ntfy.example:8443", "ntfy.example:|8443"),
        ("http://nas.local:8123", "http://nas.local:|8123"),
        ("http://…w.evil.example:65535", "http://…w.evil.example:|65535"),
        ("[fe80::1]:8080", "[fe80::1]:|8080"),
        // A server stored before such a port was refused.
        ("https://h.example:80000", "https://h.example:|80000"),
        // No port, so nothing: an IPv6 address's own colons aren't one.
        ("ntfy.sh", "ntfy.sh"), ("[fe80::1]", "[fe80::1]"), ("[::1]", "[::1]"),
        ("https://h.example", "https://h.example"), ("h.example:99999…", "h.example:99999…"),
        ("h.example:", "h.example:"), ("h.example:\u{664}\u{664}\u{663}", "h.example:\u{664}\u{664}\u{663}"), ("", ""),
    ])
    func breaksBeforeThePort(address: String, drawn: String) {
        let result = WebOrigin.breakingBeforePort(address)
        #expect(result == drawn.replacingOccurrences(of: "|", with: "\u{200B}"))
        #expect(result.replacingOccurrences(of: "\u{200B}", with: "") == address)
    }

    /// VoiceOver keeps the plain address; only what's drawn has the break
    /// (#134). `SettingsTests.testUsageByTopicIsItsOwnPage` checks the row.
    @Test("A Usage by Topic row is read out with the address as it is")
    func usageRowLabel() {
        let row = TopicStorageUsage(id: UUID(), title: "Backups", host: "ntfy.example:8443", messageCount: 24, attachmentBytes: 0)
        #expect(row.spokenLabel == "Backups, ntfy.example:8443, 24 messages")
        #expect(row.host == "ntfy.example:8443")
        #expect(row.drawnHost == "ntfy.example:\u{200B}8443")
    }

    // MARK: F-ff82fd4c76

    /// Every one of these showed its end only, or could be any length. The
    /// first is the finding; URLSession connects to the address before `%25`.
    nonisolated static let unclearIPv6Hosts = [
        "[2001:db8::bad%25" + String(repeating: "a", count: 60) + ".nas.example.com]",
        "[fe80::bad%25" + String(repeating: "a", count: 60) + ".nas.example.com]",
        "[fe80::1%25abcdefghijklmnop]",  // 16, one more than an interface name
        "[2001:db8::1%25en0]", "[::1%25lo0]", "[::ffff:127.0.0.1%25en0]", "[fec0::1%25en0]", "[fe7f::1%25en0]",
        "[fe80::1%25]", "[fe80::1%25en0%25en1]",
        // Not addresses, though Foundation takes them.
        "[v1.nas.example.com]", "[::1.nas.example.com]", "[1::2::3]", "[]",
        // `inet_pton` takes this one.
        "[2001:" + String(repeating: "0", count: 60) + "db8::1]",
    ]

    // THREAT-MODEL I15a
    @Test("F-ff82fd4c76: a zone is only for a link-local address, and no longer than an interface name", arguments: unclearIPv6Hosts)
    func f_ff82fd4c76_unclearIPv6(host: String) {
        #expect(WebOrigin("http://\(host)/x") == nil)
        #expect(throws: (any Error).self) { try NtfyServerURL("http://\(host)") }
        #expect(throws: (any Error).self) { try NtfyLink(parsing: "ntfy://\(host)/t") }
    }

    // THREAT-MODEL I19
    @Test("F-ff82fd4c76: an http action to such a host gets no button", arguments: unclearIPv6Hosts)
    func f_ff82fd4c76_noButton(host: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "http://\(host)/x")
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    // THREAT-MODEL G5
    @Test("F-ff82fd4c76: an IPv6 address is shown whole", arguments: [
        "[fe80::1%25en0]", "[febf::1%25en0]", "[fe80::1%25abcdefghijklmno]", "[::1]", "[::ffff:127.0.0.1]",
        "[2001:0db8:0000:0000:0000:0000:0000:0bad]", "[0000:0000:0000:0000:0000:ffff:255.255.255.255]",
        // The longest there is.
        "[fe80:0000:0000:0000:0000:0000:255.255.255.255%25abcdefghijklmno]",
    ])
    func f_ff82fd4c76_shownWhole(host: String) throws {
        #expect(host.count <= WebOrigin.maxShownIPv6Host)
        let url = try #require(URL(string: "http://\(host):8443/x"))
        #expect(WebOrigin(url)?.shown == "http://\(host):8443")
        #expect(url.shownDestination == "http://\(host):8443")
        #expect(HTTPActionRequest(NtfyAction(kind: .http, label: "Go", url: url.absoluteString))?.destination == "http://\(host):8443")
    }

    // THREAT-MODEL G5
    /// An attachment or a click link still names such a host.
    @Test("F-ff82fd4c76: a host that's no clear origin keeps its address and is cut after it", arguments: unclearIPv6Hosts)
    func f_ff82fd4c76_unclearIsShownFromItsBeginning(host: String) throws {
        let shown = try #require(URL(string: "https://\(host)/x")?.shownDestination)
        #expect(shown.count <= WebOrigin.maxShownIPv6Host)
        #expect(shown == host || (shown.hasSuffix("…") && host.hasPrefix(shown.dropLast())))
        #expect(!host.hasPrefix("[2001:db8::bad") || shown.hasPrefix("[2001:db8::bad%25a"))
    }

    // MARK: X-bf05050bb9

    // THREAT-MODEL I14, I15, I15a
    @Test("X-bf05050bb9: a port that can't be read isn't the server's default port", arguments: unreadablePorts, ["https", "http"])
    func x_bf05050bb9_attachment(port: String, scheme: String) throws {
        let url = try #require(URL(string: "\(scheme)://ntfy.example.com:\(port)/file/a.png"))
        for server in ["\(scheme)://ntfy.example.com", "\(scheme)://ntfy.example.com:\(scheme == "https" ? 443 : 80)"] {
            #expect(AttachmentOrigin.of(url, serverAddresses: [server]) != .server)
        }
        // Nor against a stored address that can't be read itself.
        #expect(AttachmentOrigin.of(url, serverAddresses: ["\(scheme)://ntfy.example.com:\(port)"]) != .server)
    }

    // THREAT-MODEL I15, I15a
    @Test("X-bf05050bb9: a redirect to or from such a port is refused", arguments: unreadablePorts)
    func x_bf05050bb9_redirect(port: String) throws {
        for scheme in ["https", "http"] {
            let usual = try #require(URL(string: "\(scheme)://ntfy.example.com/file/a.png"))
            let odd = try #require(URL(string: "\(scheme)://ntfy.example.com:\(port)/file/a.png"))
            let secure = try #require(URL(string: "https://ntfy.example.com:\(port)/file/a.png"))
            #expect(!SameOriginRedirect.allows(odd, from: usual))
            #expect(!SameOriginRedirect.allows(usual, from: odd))
            #expect(!SameOriginRedirect.allows(odd, from: odd))
            #expect(!SameOriginRedirect.allows(secure, from: usual, upgradingToHTTPS: true))
        }
    }

    // MARK: Server addresses

    // THREAT-MODEL I1
    @Test("X-bf05050bb9: an address or a link with such a port is refused, not taken for the default port",
          arguments: ["99999999999999999999", "0", "65536", "80000"])
    func x_bf05050bb9_serverAddress(port: String) throws {
        let address = "https://ntfy.example.com:\(port)"
        #expect(throws: NtfyError.invalidServerURL(address)) { try NtfyServerURL(address) }
        for link in ["ntfy://ntfy.example.com:\(port)/t", "ntfy://ntfy.example.com:\(port)/t?secure=false", "\(address)/t"] {
            #expect(throws: NtfyLinkError.notALink) { try NtfyLink(parsing: link) }
        }
        #expect(NtfyServer.acceptedBaseURL(address, addedAs: try NtfyServerURL("https://ntfy.example.com")) == nil)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(NtfyServerURL.self, from: JSONEncoder().encode(address))
        }
    }

    // THREAT-MODEL I1
    @Test("A host with an empty label is refused", arguments: ["ntfy.sh..", "ntfy..sh", ".ntfy.sh", "."])
    func emptyLabel(host: String) {
        #expect(throws: NtfyError.invalidServerURL(host)) { try NtfyServerURL(host) }
    }

    /// The literals are what the code before #121 gave. A different one
    /// forgets every alert record of a server (#119), and `string` is what the
    /// relay's topic hashes are made from.
    // THREAT-MODEL I10
    @Test("An address keeps its spelling and its alert record's name", arguments: [
        ("ntfy.example.com", "https://ntfy.example.com", "https://ntfy.example.com:443"),
        ("https://NTFY.example.com:443/", "https://ntfy.example.com:443", "https://ntfy.example.com:443"),
        ("https://ntfy.example.com.", "https://ntfy.example.com.", "https://ntfy.example.com:443"),
        ("https://ntfy.example.com:8443", "https://ntfy.example.com:8443", "https://ntfy.example.com:8443"),
        ("https://ntfy.example.com:", "https://ntfy.example.com", "https://ntfy.example.com:443"),
        ("https://ntfy.example.com:0443", "https://ntfy.example.com:443", "https://ntfy.example.com:443"),
        ("http://nas.local", "http://nas.local", "http://nas.local:80"),
        ("http://192.168.1.5:8080", "http://192.168.1.5:8080", "http://192.168.1.5:8080"),
        ("http://[::1]:2586", "http://[::1]:2586", "http://[::1]:2586"),
        ("http://[fe80::1%25en0]", "http://[fe80::1%25en0]", "http://[fe80::1%25en0]:80"),
        ("https://b\u{FC}cher.example", "https://xn--bcher-kva.example", "https://b%C3%BCcher.example:443"),
        ("https://xn--bcher-kva.example:8443", "https://xn--bcher-kva.example:8443", "https://b%C3%BCcher.example:8443"),
    ])
    func spellingsAreUnchanged(address: String, string: String, record: String) throws {
        let server = try NtfyServerURL(address)
        #expect(server.string == string)
        #expect(server.originString == record)
        #expect(NtfyServer(baseURL: server).hashBaseURL == string)
    }

    // MARK: A server stored before its address was refused

    // THREAT-MODEL I1
    @MainActor
    @Test("A stored server whose address is now refused keeps its messages, isn't contacted, says so, and can be removed with its sign-in")
    func storedServerWithARefusedAddress() async throws {
        let address = "https://ntfy.example.com:\(Self.hugePort)"
        let container = try PondpingSchema.container(.inMemory)
        let context = ModelContext(container)
        context.insert(Server(baseURL: address, authKind: .token, usesRelay: true))
        try context.save()
        let store = SwiftDataStore(modelContainer: container, alerted: nil, now: { TestDate.storeNow })
        let server = try #require(try await store.servers().first)
        let topic = try await store.addSubscription(topic: "alerts", serverID: server.id)
        try await store.upsert([Sample.message("m1")], subscriptionID: topic.id, advancesSyncMarker: true)
        let credentials = ClearedAddresses()
        let stub = StubNtfyAPI()
        let sync = SyncEngine(subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory)
        let manager = SubscriptionManager(subscriptions: store, messages: store, credentials: credentials, makeAPI: stub.factory, sync: sync)

        await sync.startLive()
        await sync.refresh()
        #expect(sync.state(for: server.id) == .failed(SyncEngine.unusableAddress))
        #expect(stub.polls.isEmpty && stub.streams.isEmpty)
        #expect(try await store.message(id: MessageID(subscriptionID: topic.id, ntfyID: "m1")) != nil)
        #expect(RelayTargets(servers: [server], subscriptions: [topic]).targets.isEmpty)
        let file = try #require(URL(string: "\(address)/file/a.png"))
        #expect(AttachmentOrigin.of(file, serverAddresses: server.serverAddresses) != .server)

        try await manager.removeServer(id: server.id)
        #expect(try await store.servers().isEmpty)
        #expect(credentials.cleared == [address])
    }
}

/// Notes which addresses' sign-ins were cleared.
nonisolated private final class ClearedAddresses: NtfyCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _cleared: [String] = []
    var cleared: [String] { lock.withLock { _cleared } }

    func load(for server: NtfyServerURL) throws -> NtfyCredentials? { nil }
    func save(_ credentials: NtfyCredentials, for server: NtfyServerURL) throws {}
    func clear(address: String) throws { lock.withLock { _cleared.append(address) } }
}
