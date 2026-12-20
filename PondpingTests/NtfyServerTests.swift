//
//  NtfyServerTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Server addresses, topic names, and the topic hash the push relay routes on
/// (#3).
@Suite("ntfy server and topic hash")
struct NtfyServerTests {

    // MARK: Topic hash

    /// The expected values are the ones ntfy's own test suite asserts in
    /// `server/server_test.go`: `TestServer_UpstreamBaseURL_Success` publishes
    /// to `/mytopic` with `BaseURL = "http://myserver.internal"` and requires
    /// the upstream request path to be this hash. The `_With_Access_Token`
    /// test does the same for `/mytopic1`. If these fail, pushes would be
    /// routed to nobody.
    @Test(
        "The topic hash matches the ntfy server's own tests",
        arguments: [
            ("mytopic", "87c9cddf7b0105f5fe849bf084c6e600be0fde99be3223335199b4965bd7b735"),
            ("mytopic1", "a1c72bcb4daf5af54d13ef86aea8f76c11e8b88320d55f1811d5d7b173bcc1df"),
        ]
    )
    func hashMatchesServer(topic: String, expected: String) {
        #expect(NtfyTopicHash.hash(baseURL: "http://myserver.internal", topic: topic) == expected)
    }

    /// Computed independently with `printf '%s' '<url>' | shasum -a 256`,
    /// which is what the Go code's `fmt.Sprintf("%x", sha256.Sum256(...))` is.
    @Test("The hash is lowercase hex of SHA-256 over base/topic, ports and all")
    func hashWithPort() {
        let hash = NtfyTopicHash.hash(baseURL: "http://192.168.1.10:8080", topic: "alerts")
        #expect(hash == "5562acb923bb7d34fcdafd340b8bb53ef66b385cfafe29021fb61dca3ad2b61e")
    }

    @Test("A trailing slash on the base URL doesn't change the hash, since ntfy trims it")
    func hashTrimsSlash() {
        #expect(
            NtfyTopicHash.hash(baseURL: "http://myserver.internal/", topic: "mytopic")
                == NtfyTopicHash.hash(baseURL: "http://myserver.internal", topic: "mytopic")
        )
    }

    @Test("The server's reported base_url wins over the typed address for hashing")
    func hashPrefersServerBaseURL() throws {
        let typed = try NtfyServerURL("http://MyServer.internal:80")
        var server = NtfyServer(baseURL: typed)
        #expect(server.hashBaseURL == "http://myserver.internal:80")

        server.config = NtfyServerConfig(baseURL: "http://myserver.internal")
        #expect(server.topicHash("mytopic") == "87c9cddf7b0105f5fe849bf084c6e600be0fde99be3223335199b4965bd7b735")
    }

    // THREAT-MODEL G4
    @Test(
        "A reported base_url is accepted only for the same scheme, host and port (#49)",
        arguments: [
            ("https://ntfy.example.com", true),
            ("https://ntfy.example.com/", true),
            ("HTTPS://NTFY.example.com:443", true),
            ("https://ntfy.example.com.", true),
            ("http://ntfy.example.com", false),
            ("https://ntfy.example.com:8443", false),
            ("https://other.example", false),
            ("https://ntfy.example.com.evil.example", false),
            ("https://ntfy.example.com/sub", false),
            ("https://user@ntfy.example.com", false),
            ("ntfy.example.com", false),
            ("ftp://ntfy.example.com", false),
            ("not a url", false),
        ]
    )
    func acceptedBaseURL(reported: String, accepted: Bool) throws {
        let added = try NtfyServerURL("https://ntfy.example.com")
        #expect((NtfyServer.acceptedBaseURL(reported, addedAs: added) == reported) == accepted)
        #expect(NtfyServer.acceptedBaseURL(nil, addedAs: added) == nil)
    }

    @Test("A reported base_url on another origin doesn't change the hash (#49)")
    func hashIgnoresOtherOrigin() throws {
        let typed = try NtfyServerURL("https://hostile.example")
        let server = NtfyServer(baseURL: typed, config: NtfyServerConfig(baseURL: "https://ntfy.example.com"))
        #expect(server.hashBaseURL == "https://hostile.example")
    }

    // MARK: Base URL normalisation

    // THREAT-MODEL I1
    @Test(
        "Addresses normalise to scheme://host[:port]",
        arguments: [
            ("ntfy.example.com", "https://ntfy.example.com"),
            ("  https://ntfy.example.com/  ", "https://ntfy.example.com"),
            ("HTTPS://NTFY.Example.COM", "https://ntfy.example.com"),
            ("http://ntfy.lan:8080", "http://ntfy.lan:8080"),
            ("https://ntfy.example.com:443", "https://ntfy.example.com:443"),
            ("http://[::1]:2586", "http://[::1]:2586"),
            ("10.0.0.5", "https://10.0.0.5"),
        ]
    )
    func normalises(input: String, expected: String) throws {
        #expect(try NtfyServerURL(input).string == expected)
    }

    // THREAT-MODEL I1
    @Test(
        "Addresses ntfy can't serve from are rejected",
        arguments: [
            "",
            "ftp://ntfy.example.com",
            "https://ntfy.example.com/ntfy",
            "https://ntfy.example.com/?x=1",
            "https://ntfy.example.com/#top",
            "https://user:pass@ntfy.example.com",
            "https://",
        ]
    )
    func rejects(input: String) {
        #expect(throws: NtfyError.invalidServerURL(input)) { try NtfyServerURL(input) }
    }

    @Test("Two spellings of one server are equal, and round-trip through Codable")
    func equalityAndCoding() throws {
        let a = try NtfyServerURL("NTFY.example.com/")
        let b = try NtfyServerURL("https://ntfy.example.com")
        #expect(a == b)
        let decoded = try JSONDecoder().decode(NtfyServerURL.self, from: JSONEncoder().encode(a))
        #expect(decoded == a)
        #expect(a.displayName == "ntfy.example.com")
        #expect(try NtfyServerURL("http://ntfy.lan:8080").displayName == "ntfy.lan:8080")
    }

    @Test("ntfy.sh is recognised, so its topics can be labelled as having no instant push")
    func ntfySH() throws {
        #expect(NtfyServer(baseURL: try NtfyServerURL("ntfy.sh")).isNtfySH)
        #expect(!NtfyServer(baseURL: try NtfyServerURL("ntfy.example.com")).isNtfySH)
    }

    // THREAT-MODEL I26
    @Test("F-60e4618721: ntfy.sh is recognised in any spelling, so its topics never go to the relay (#85)",
          arguments: ["https://ntfy.sh:443", "ntfy.sh.", "https://ntfy.sh.:443/", "NTFY.SH", "http://ntfy.sh", "ntfy.sh:8443"])
    func ntfySHSpellings(_ address: String) throws {
        let url = try NtfyServerURL(address)
        #expect(url.isNtfySH)
        #expect(NtfyServer(baseURL: url).isNtfySH)
    }

    @Test("F-60e4618721: a host that only contains ntfy.sh isn't ntfy.sh (#85)",
          arguments: ["ntfy.sh.example.com", "my-ntfy.sh", "ntfy.shop", "ntfy.example.com"])
    func notNtfySH(_ address: String) throws {
        #expect(!(try NtfyServerURL(address)).isNtfySH)
    }

    // MARK: Topics

    // THREAT-MODEL I2
    @Test("Topic names follow the server's regex")
    func topicNames() {
        #expect(NtfyTopic.isValid("alerts"))
        #expect(NtfyTopic.isValid("My-Topic_42"))
        #expect(NtfyTopic.isValid(String(repeating: "a", count: 64)))
        #expect(!NtfyTopic.isValid(""))
        #expect(!NtfyTopic.isValid(String(repeating: "a", count: 65)))
        #expect(!NtfyTopic.isValid("a/b"))
        #expect(!NtfyTopic.isValid("a?b"))
        #expect(!NtfyTopic.isValid("a b"))
        #expect(!NtfyTopic.isValid("café"))
    }

    // THREAT-MODEL I2
    @Test("Topic URLs join multiple topics with commas, and refuse a bad name")
    func topicURLs() throws {
        let server = try NtfyServerURL("ntfy.example.com")
        #expect(try server.url(topics: ["a", "b"], suffix: "json").absoluteString == "https://ntfy.example.com/a,b/json")
        #expect(throws: NtfyError.invalidTopic("../v1")) { try server.url(topics: ["ok", "../v1"]) }
        #expect(throws: NtfyError.invalidTopic("")) { try server.url(topics: []) }
    }

    // MARK: Config

    @Test("/v1/config decodes the fields Pondping uses and ignores the rest")
    func config() throws {
        let config = try JSONDecoder().decode(NtfyServerConfig.self, from: Fixture.data("ntfy-config"))
        #expect(config.baseURL == "https://ntfy.Example.com", "kept verbatim: the server hashes it as written")
        #expect(config.enableLogin)
        #expect(!config.requireLogin)
        #expect(config.enableReservations)
        #expect(config.disallowedTopics.contains("v1"))
    }

    @Test("An empty base_url means the server has none set")
    func configWithoutBaseURL() throws {
        let config = try JSONDecoder().decode(NtfyServerConfig.self, from: Data(#"{"base_url":""}"#.utf8))
        #expect(config.baseURL == nil)
        #expect(!config.enableLogin)
    }
}
