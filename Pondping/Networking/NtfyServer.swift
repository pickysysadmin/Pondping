//
//  NtfyServer.swift
//  Pondping
//

import CryptoKit
import Foundation

/// A normalised ntfy server address: `scheme://host[:port]`, with no trailing
/// slash and no path (#3).
///
/// Normalisation matters beyond tidiness, because the address feeds the topic
/// hash the push relay routes on (see `NtfyTopicHash`). Two spellings of the
/// same server must hash alike, so the scheme and host are lowercased and a
/// trailing `/` is dropped. Both are safe: URL schemes and hosts aren't case
/// sensitive, and ntfy itself trims the slash from `base-url`.
///
/// The port is kept as typed, not dropped when it's the scheme's default.
/// ntfy hashes its `base-url` setting verbatim, so `https://host:443` and
/// `https://host` really are different hashes. When the two disagree,
/// `NtfyServer.hashBaseURL` prefers what the server reports about itself.
///
/// `http` is accepted because ntfy accepts it for `base-url`, and a server on
/// the LAN often has no certificate. Whether ATS lets the request through is
/// the Servers screen's concern (#6), not this type's.
nonisolated struct NtfyServerURL: Sendable, Hashable, Codable, CustomStringConvertible {

    /// The canonical form, for example `https://ntfy.example.com`.
    let string: String

    /// Parses what a user typed. A bare host gets `https://`.
    init(_ input: String) throws(NtfyError) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/"
        else {
            throw .invalidServerURL(input)
        }
        components.scheme = scheme
        // `percentEncodedHost` keeps an IPv6 literal's brackets, which the
        // decoded `host` setter would reject.
        components.percentEncodedHost = components.percentEncodedHost?.lowercased()
        components.path = ""
        guard let canonical = components.string else { throw .invalidServerURL(input) }
        self.string = canonical
    }

    var url: URL { URL(string: string)! }

    var description: String { string }

    /// For display: the host, plus the port when one was given.
    var displayName: String {
        guard let components = URLComponents(string: string), let host = components.host else {
            return string
        }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// `<base>/<topics>`, or `<base>/<topics>/<suffix>`. Topics are validated
    /// first, so nothing in them can escape the path segment.
    func url(topics: [String], suffix: String? = nil) throws(NtfyError) -> URL {
        guard !topics.isEmpty else { throw .invalidTopic("") }
        for topic in topics where !NtfyTopic.isValid(topic) {
            throw .invalidTopic(topic)
        }
        var path = string + "/" + topics.joined(separator: ",")
        if let suffix { path += "/" + suffix }
        return URL(string: path)!
    }

    // MARK: Codable as a plain string

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        try self.init(raw)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(string)
    }
}

/// ntfy's topic name rule, copied from `topicRegex` in the server's
/// `server.go`. The Android and web apps enforce the same one.
nonisolated enum NtfyTopic {
    static func isValid(_ topic: String) -> Bool {
        guard (1...64).contains(topic.utf8.count) else { return false }
        return topic.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)      // 0-9
                || (byte >= 0x41 && byte <= 0x5A)  // A-Z
                || (byte >= 0x61 && byte <= 0x7A)  // a-z
                || byte == 0x2D || byte == 0x5F    // - _
        }
    }
}

/// The hash a self-hosted ntfy server sends its upstream (the Pondping relay)
/// instead of the topic name (#3, #12).
///
/// It must match `forwardPollRequest` in the ntfy server's `server.go`
/// byte for byte, or pushes are routed to nobody:
///
/// ```go
/// topicURL := fmt.Sprintf("%s/%s", s.config.BaseURL, m.Topic)
/// topicHash := fmt.Sprintf("%x", sha256.Sum256([]byte(topicURL)))
/// ```
///
/// That's lowercase hex of SHA-256 over `<base-url>/<topic>`, where
/// `base-url` is the server's setting with any trailing `/` removed.
nonisolated enum NtfyTopicHash {
    static func hash(baseURL: String, topic: String) -> String {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        let digest = SHA256.hash(data: Data("\(base)/\(topic)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// What a server says about itself at `GET /v1/config`.
///
/// Only the fields Pondping has a use for. All are optional, because the
/// endpoint is newer than some servers still in service and a field can be
/// dropped in a future release.
nonisolated struct NtfyServerConfig: Decodable, Sendable, Equatable {
    /// The server's `base-url` setting, or empty when it isn't set. This is
    /// the string the server hashes topics with (see `NtfyServer`).
    var baseURL: String?
    var enableLogin: Bool
    var requireLogin: Bool
    var enableSignup: Bool
    var enableReservations: Bool
    var disallowedTopics: [String]

    init(
        baseURL: String? = nil,
        enableLogin: Bool = false,
        requireLogin: Bool = false,
        enableSignup: Bool = false,
        enableReservations: Bool = false,
        disallowedTopics: [String] = []
    ) {
        self.baseURL = baseURL
        self.enableLogin = enableLogin
        self.requireLogin = requireLogin
        self.enableSignup = enableSignup
        self.enableReservations = enableReservations
        self.disallowedTopics = disallowedTopics
    }

    private enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case enableLogin = "enable_login"
        case requireLogin = "require_login"
        case enableSignup = "enable_signup"
        case enableReservations = "enable_reservations"
        case disallowedTopics = "disallowed_topics"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        baseURL = base.isEmpty ? nil : base
        enableLogin = try c.decodeIfPresent(Bool.self, forKey: .enableLogin) ?? false
        requireLogin = try c.decodeIfPresent(Bool.self, forKey: .requireLogin) ?? false
        enableSignup = try c.decodeIfPresent(Bool.self, forKey: .enableSignup) ?? false
        enableReservations = try c.decodeIfPresent(Bool.self, forKey: .enableReservations) ?? false
        disallowedTopics = try c.decodeIfPresent([String].self, forKey: .disallowedTopics) ?? []
    }
}

/// A server the user has added: its address and what it reported about
/// itself (#3). The SwiftData model in #4 stores these fields, and the
/// credentials stay in the Keychain (`NtfyCredentialStore`).
nonisolated struct NtfyServer: Sendable, Equatable {

    static let ntfySH = try! NtfyServerURL("https://ntfy.sh")

    var baseURL: NtfyServerURL
    /// The last `/v1/config` answer, or nil if the server has none.
    var config: NtfyServerConfig?

    init(baseURL: NtfyServerURL, config: NtfyServerConfig? = nil) {
        self.baseURL = baseURL
        self.config = config
    }

    /// The base URL topic hashes are computed with.
    ///
    /// The server hashes with its own `base-url` setting, exactly as written,
    /// which isn't necessarily what the user typed: they may have used an IP
    /// address, a LAN name, or a different case. `/v1/config` reports that
    /// setting, so it wins when present, and the typed URL is the fallback.
    /// The add-server sheet warns about a mismatch between the two
    /// (`ConnectionCheck.pushWarning`, #6), because pushes won't arrive until
    /// it's fixed.
    var hashBaseURL: String { config?.baseURL ?? baseURL.string }

    func topicHash(_ topic: String) -> String {
        NtfyTopicHash.hash(baseURL: hashBaseURL, topic: topic)
    }

    /// ntfy.sh only wakes the official app, so its topics never get instant
    /// push in Pondping (#20). The UI labels them.
    var isNtfySH: Bool { baseURL == Self.ntfySH }
}
