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
/// `NtfyServer.hashBaseURL` prefers what the server reports about itself, if
/// it's the same origin (#49).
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
        // Setting the host above also decodes and normalises it on OS 27:
        // `ntfy%2Esh` becomes `ntfy.sh`, and a host that decodes to a newline
        // or a bidi override leaves no `string`. That isn't documented, and
        // an IPv6 zone skips it, so the result is checked (#98).
        guard let canonical = components.string,
              let canonicalHost = URLComponents(string: canonical)?.encodedHost,
              Self.isPlainHost(canonicalHost)
        else { throw .invalidServerURL(input) }
        self.string = canonical
    }

    /// Whether a host has no percent escape left, apart from the `%25` before
    /// a link-local IPv6 address's zone (`[fe80::1%25en0]`), which must be a
    /// plain interface name (#98, X-486c11c426). An escape would let one host
    /// have two spellings, so `isNtfySH` could miss ntfy.sh, and
    /// `displayName` would show it decoded, line breaks and all.
    ///
    /// Pass it `encodedHost`, not `percentEncodedHost`, which escapes every
    /// international name, even one written as `xn--…`.
    private static func isPlainHost(_ host: String) -> Bool {
        guard host.contains("%") else { return true }
        guard host.hasPrefix("["), host.hasSuffix("]"), let mark = host.range(of: "%25") else { return false }
        let zone = host[mark.upperBound...].dropLast()
        return !host[..<mark.lowerBound].contains("%") && !zone.isEmpty && zone.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A)  // 0-9, a-z
                || byte == 0x2D || byte == 0x2E || byte == 0x5F                // - . _
        }
    }

    var url: URL { URL(string: string)! }

    var description: String { string }

    /// Whether the two name the same scheme, host and port, with default
    /// ports filled in and a rooted name's trailing dot ignored, the rule
    /// `AttachmentOrigin` uses. `https://host` and `https://host:443` are the
    /// same origin even though they hash differently.
    func hasSameOrigin(as other: NtfyServerURL) -> Bool {
        Origin(self) == Origin(other)
    }

    /// Whether this is ntfy.sh in any spelling: by host, ignoring the scheme,
    /// the port and a rooted name's trailing dot (#85, F-60e4618721). An exact
    /// match against `https://ntfy.sh` let `https://ntfy.sh:443` or
    /// `ntfy.sh.` through as a self-hosted server, so its topics' hashes went
    /// to the relay, which I26 rules out. The host alone rather than
    /// `hasSameOrigin`, so `http://ntfy.sh` and an odd port count too: ntfy.sh
    /// never forwards to the relay on any of them, so their hashes would only
    /// tell it which topics the device follows.
    var isNtfySH: Bool {
        guard var host = URLComponents(string: string)?.percentEncodedHost else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        return host == "ntfy.sh"
    }

    private struct Origin: Equatable {
        let scheme: String?
        let host: String?
        let port: Int?

        init(_ address: NtfyServerURL) {
            let components = URLComponents(string: address.string)
            scheme = components?.scheme
            var host = components?.percentEncodedHost
            if host?.hasSuffix(".") == true { host?.removeLast() }
            self.host = host
            port = components?.port ?? (scheme == "https" ? 443 : 80)
        }
    }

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
        // One too long to be an address counts as not reported (#98).
        let base = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        baseURL = base.isEmpty || base.utf8.count > NtfyAccount.maxBaseURLBytes ? nil : base
        enableLogin = try c.decodeIfPresent(Bool.self, forKey: .enableLogin) ?? false
        requireLogin = try c.decodeIfPresent(Bool.self, forKey: .requireLogin) ?? false
        enableSignup = try c.decodeIfPresent(Bool.self, forKey: .enableSignup) ?? false
        enableReservations = try c.decodeIfPresent(Bool.self, forKey: .enableReservations) ?? false
        disallowedTopics = try c.decodeIfPresent([String].self, forKey: .disallowedTopics) ?? []
    }
}

/// What a server says about the signed-in account at `GET /v1/account`,
/// reduced to the topics the account has saved (#79).
///
/// ntfy's web app has kept a signed-in user's subscriptions on the server
/// since v2.0.0, so subscribing there once makes each Pondping device one
/// tap away from the same list, with no iCloud (#66, Principle 1).
///
/// **Everything here is untrusted** (#54). Checked on the dev instance on
/// 2026-12-19:
/// - An anonymous request also gets 200, with `role: "anonymous"` and no
///   `subscriptions`, so a 200 isn't proof of a sign-in: `isSignedIn` is.
/// - `subscriptions` is left out when the list is empty, and `display_name`
///   can be null.
/// - Each entry carries its own `base_url`, which the server reports. It
///   decides nothing until `topics(on:)` holds it to the added origin.
///
/// Decoding is lossy per entry, like `NtfyClient.decodePoll`: one entry
/// that doesn't decode is skipped rather than hiding the rest. At most
/// `maxEntries` are read, and a display name is cut to
/// `maxDisplayNameLength`.
nonisolated struct NtfyAccount: Decodable, Sendable, Equatable {

    /// One saved subscription as the server sent it.
    struct Entry: Decodable, Sendable, Hashable {
        /// Which server the web app subscribed on. Reported, not trusted.
        var baseURL: String
        var topic: String
        var displayName: String?

        init(baseURL: String, topic: String, displayName: String? = nil) {
            self.baseURL = baseURL
            self.topic = topic
            self.displayName = NtfyAccount.boundedName(displayName)
        }

        private enum CodingKeys: String, CodingKey {
            case baseURL = "base_url"
            case topic
            case displayName = "display_name"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let baseURL = try c.decode(String.self, forKey: .baseURL)
            let topic = try c.decode(String.self, forKey: .topic)
            // A long `base_url` or topic can't be valid, so it isn't kept to
            // be checked later.
            guard baseURL.utf8.count <= NtfyAccount.maxBaseURLBytes, topic.utf8.count <= 64 else {
                throw DecodingError.dataCorruptedError(forKey: .topic, in: c, debugDescription: "too long")
            }
            self.init(
                baseURL: baseURL,
                topic: topic,
                displayName: try? c.decodeIfPresent(String.self, forKey: .displayName)
            )
        }
    }

    /// The most entries read from one answer, bad ones included (#105,
    /// X-d80fe16d08). A reader with more saved
    /// topics than this is far past what a sidebar is for, and the cap keeps
    /// a hostile list from filling the import sheet and the store (#54).
    static let maxEntries = 500

    /// A display name longer than this is cut. It's shown in the sidebar,
    /// on one or two lines, so nothing past it would be read anyway.
    static let maxDisplayNameLength = 128

    /// The same cut in Unicode scalars, because one `Character` can hold any
    /// number of combining marks (#86). Room for 128 joined emoji such as a
    /// family of four, which is 7 scalars.
    static let maxDisplayNameScalars = 1024

    /// Longer than any server address a reader would type.
    static let maxBaseURLBytes = 2048

    var username: String?
    var role: String?
    var entries: [Entry]

    init(username: String? = nil, role: String? = nil, entries: [Entry] = []) {
        self.username = username
        self.role = role
        self.entries = Array(entries.prefix(Self.maxEntries))
    }

    /// Whether the request was signed in. ntfy answers an anonymous one with
    /// `role: "anonymous"` and a 200, and a server too old to send a role
    /// has no saved subscriptions to offer either.
    var isSignedIn: Bool {
        guard let role else { return false }
        return role != "anonymous"
    }

    /// The saved topics that belong to the server at `added`, and how many
    /// were left out because their `base_url` names another one.
    ///
    /// **Only the added origin counts** (#79, #49). The account's list is
    /// the server's word about where each topic lives. Taking another
    /// host's entry would subscribe on this server to a topic the reader
    /// meant elsewhere at best, and a server never gets to create a server
    /// or point the reader's credentials somewhere new. So an entry is kept
    /// only when `NtfyServer.acceptedBaseURL` accepts its `base_url` for
    /// this server: the same scheme, host and port. Topics are checked with
    /// the rule a typed one meets, and a topic listed twice is kept once,
    /// with the first name given.
    func topics(on added: NtfyServerURL) -> (topics: [Entry], elsewhere: Int) {
        guard isSignedIn else { return ([], 0) }
        var kept: [Entry] = []
        var seen: Set<String> = []
        var elsewhere = 0
        for entry in entries {
            guard NtfyServer.acceptedBaseURL(entry.baseURL, addedAs: added) != nil else {
                elsewhere += 1
                continue
            }
            guard NtfyTopic.isValid(entry.topic), seen.insert(entry.topic).inserted else { continue }
            kept.append(entry)
        }
        return (kept, elsewhere)
    }

    /// Trimmed, on one line, with control characters and the ones that
    /// reorder text (#93) gone, and cut to
    /// `maxDisplayNameLength` characters and `maxDisplayNameScalars` scalars.
    /// Empty becomes nil, so the topic is shown, as for a typed name. For
    /// every name somebody else chose: an account's, or a link's (#86).
    static func boundedName(_ name: String?) -> String? {
        guard let name else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in name.removingBidiControls.unicodeScalars {
            if scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let cut = String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(maxDisplayNameScalars)))
        return String(cut.prefix(maxDisplayNameLength))
    }

    private enum CodingKeys: String, CodingKey {
        case username, role, subscriptions
    }

    /// Accepts anything that's a JSON value, so a bad entry can be stepped
    /// over in an unkeyed container.
    private struct Skipped: Decodable {
        init(from decoder: any Decoder) throws {}
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try? c.decodeIfPresent(String.self, forKey: .username)
        role = try? c.decodeIfPresent(String.self, forKey: .role)
        var entries: [Entry] = []
        if var list = try? c.nestedUnkeyedContainer(forKey: .subscriptions) {
            for _ in 0..<Self.maxEntries where !list.isAtEnd {
                if let entry = try? list.decode(Entry.self) {
                    entries.append(entry)
                } else if (try? list.decode(Skipped.self)) == nil {
                    break
                }
            }
        }
        self.entries = entries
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
    /// which can differ from the typed address in case or an explicit default
    /// port. `/v1/config` would report that setting (stock ntfy sends it
    /// empty), so an accepted one wins and the typed URL is the fallback.
    ///
    /// Only an accepted one (`acceptedBaseURL`, #49): a server that could name
    /// any address here could claim another server's hash, and RelayTargets
    /// keeps only one subscription per hash, so that server's pushes would
    /// poll this one.
    var hashBaseURL: String { Self.acceptedBaseURL(config?.baseURL, addedAs: baseURL) ?? baseURL.string }

    /// The `base_url` a server reported, if Pondping may treat it as the
    /// server's own address, otherwise nil (#49).
    ///
    /// It counts as the server's origin: it decides the topic hash, which
    /// attachments download without a tap, and where the reader's credentials
    /// go. So it must be a well-formed server address with an explicit scheme
    /// and the **same scheme, host and port** as the address the reader added.
    /// Anything else, including an `http` downgrade, an `https` upgrade or
    /// another host, is ignored and the added address is used instead. What
    /// that leaves is a different spelling of the same origin, which is the
    /// case the field is for: a `base-url` of `https://host:443`, or with a
    /// trailing slash or another case.
    ///
    /// This is checked where the value is read, not only where it's stored,
    /// so a row stored before #49 is held to the same rule.
    ///
    /// Trimmed and bounded (#98, X-2925c00a0b). The result is hashed for every
    /// topic on each registration check and each push, and the parser ignores
    /// surrounding whitespace, so a server could pad its address to 1 MiB.
    static func acceptedBaseURL(_ reported: String?, addedAs added: NtfyServerURL) -> String? {
        guard let reported, reported.utf8.count <= NtfyAccount.maxBaseURLBytes else { return nil }
        let trimmed = reported.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"),
              let parsed = try? NtfyServerURL(trimmed),
              parsed.hasSameOrigin(as: added) else { return nil }
        return trimmed
    }

    func topicHash(_ topic: String) -> String {
        NtfyTopicHash.hash(baseURL: hashBaseURL, topic: topic)
    }

    /// ntfy.sh only wakes the official app, so its topics never get instant
    /// push in Pondping (#20). The UI labels them.
    var isNtfySH: Bool { baseURL.isNtfySH }
}
