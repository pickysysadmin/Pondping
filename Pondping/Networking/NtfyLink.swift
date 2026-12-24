//
//  NtfyLink.swift
//  Pondping
//

import Foundation

/// A link to one topic on one server (#14): an `ntfy://` link opened from
/// outside the app (Camera's QR scanner, Safari, Messages), or an
/// `ntfy://`, `https://` or `http://` link pasted into a sheet. Both paths
/// parse here, so they accept and refuse the same links.
///
/// The `ntfy://` rules are the ntfy Android app's (`DetailActivity` and
/// `extractBaseUrl`), so a link that works there works here, as the docs
/// at docs.ntfy.sh/subscribe/phone describe:
///
/// - `ntfy://<host>[:port]/<topic>` means `https://`. `?secure=false` (or
///   `0`) means `http://`.
/// - `?display=<name>` is a display name, with `+` as a space.
/// - The path is exactly one topic: no prefix, nothing after it.
/// - A port equal to the scheme's default is dropped, as Android drops it.
///
/// ntfy-ios PR 51 (unmerged, MIT) reads the same rules, and Pondping follows
/// its reading of `secure=0` and of credentials and fragments as refusals.
///
/// An `https://` or `http://` link is a topic's web address, the one the
/// ntfy web app shows and `curl` posts to. Its port is kept as written,
/// because `NtfyServerURL` keeps ports as typed for the topic hash.
///
/// Parsing never contacts anything. A link only prefills a sheet; the reader
/// still confirms before Pondping talks to the server (#14).
nonisolated struct NtfyLink: Sendable, Hashable, Identifiable {

    let server: NtfyServerURL
    let topic: String
    /// From `?display=`, or nil when absent or blank. Whoever wrote the link
    /// chose it, so it's a `ForeignName` (#86).
    let displayName: ForeignName?

    var id: String { server.string + "/" + topic }

    init(server: NtfyServerURL, topic: String, displayName: ForeignName? = nil) {
        self.server = server
        self.topic = topic
        self.displayName = displayName
    }

    /// Parses a URL handed to the app by the system.
    init(_ url: URL) throws(NtfyLinkError) {
        try self.init(parsing: url.absoluteString)
    }

    /// Parses pasted text. Surrounding whitespace and newlines are ignored,
    /// since a copy from Messages or a terminal often carries some.
    init(parsing text: String) throws(NtfyLinkError) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("://"),
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme
        else { throw .notALink }

        let scheme = rawScheme.lowercased()
        guard ["ntfy", "https", "http"].contains(scheme) else { throw .unsupportedScheme(Self.shown(rawScheme)) }
        // Credentials in a link would end up in the Keychain without the
        // reader typing them, and a fragment means it's a page, not a topic.
        guard components.user == nil, components.password == nil, components.fragment == nil,
              // origin-rule: only passed on to NtfyServerURL
              let host = components.percentEncodedHost, !host.isEmpty
        else { throw .notALink }

        // Empty segments are skipped, as Android's `Uri.getPathSegments`
        // skips them, so a trailing slash is fine.
        let segments = components.percentEncodedPath.split(separator: "/")
        guard let first = segments.first else { throw .noTopic }
        guard segments.count == 1 else { throw .notOneTopic }
        let topic = String(first)
        guard NtfyTopic.isValid(topic), !Self.reservedPaths.contains(topic.lowercased()) else {
            throw .invalidTopic(Self.shown(topic))
        }

        let query = Self.queryValues(components)
        let baseScheme: String
        if scheme == "ntfy" {
            let secure = query["secure"].map { !["false", "0"].contains($0.lowercased()) } ?? true
            baseScheme = secure ? "https" : "http"
        } else {
            baseScheme = scheme
        }

        // The port as written, so one that can't be read refuses the link.
        // Left out, the link opened the default port's server (#121).
        let address = baseScheme + "://" + host
        guard var server = try? NtfyServerURL(address + (components.portText.map { ":" + $0 } ?? "")) else { throw .notALink }
        if scheme == "ntfy", server.origin.hasDefaultPort, let portless = try? NtfyServerURL(address) { server = portless }

        // Bounded here, not when it's stored, so the name in the sheet's
        // field is the one the reader confirms (#86).
        self.init(server: server, topic: topic, displayName: ForeignName(query["display"]))
    }

    /// A refused part of the link, as its message quotes it: decoded, and held
    /// to the same bound as a display name, since whoever wrote the link chose
    /// it (#98, F-4a91a1f4bb). One that decodes to nothing visible stays
    /// encoded, so the message still says what was wrong.
    private static func shown(_ part: String) -> String {
        (ForeignName(part.removingPercentEncoding) ?? ForeignName(part))?.text ?? ""
    }

    /// Paths an ntfy server serves its own pages and API from, which its
    /// `disallowedTopics` list keeps from ever being topics. A pasted
    /// `https://ntfy.sh/app` is the web app, not a topic called "app".
    static let reservedPaths: Set<String> = [
        "docs", "static", "file", "app", "metrics", "account", "settings", "signup", "login", "v1",
    ]

    /// Query values with `+` read as a space, as Android's
    /// `Uri.getQueryParameter` reads them. The docs' own example is
    /// `?display=My+Topic`. `URLComponents.queryItems` leaves `+` alone.
    private static func queryValues(_ components: URLComponents) -> [String: String] {
        var values: [String: String] = [:]
        for item in components.percentEncodedQueryItems ?? [] where values[item.name] == nil {
            let raw = (item.value ?? "").replacingOccurrences(of: "+", with: " ")
            values[item.name] = raw.removingPercentEncoding ?? raw
        }
        return values
    }
}

/// Why a link was refused, worded for the sheet that shows it.
nonisolated enum NtfyLinkError: Error, Equatable, Sendable {
    case notALink
    case unsupportedScheme(String)
    case noTopic
    case notOneTopic
    case invalidTopic(String)

    var message: String {
        switch self {
        case .notALink:
            "That isn't a link to an ntfy topic. Copy a link such as ntfy://ntfy.example.com/mytopic or https://ntfy.example.com/mytopic."
        case .unsupportedScheme(let scheme):
            "Links starting with \(scheme):// can't be subscribed to. Use an ntfy://, https:// or http:// link."
        case .noTopic:
            "That link is to a server, not a topic. Copy the link to the topic itself."
        case .notOneTopic:
            "That link has more than a topic in it. A topic link is the server followed by one topic name."
        case .invalidTopic(let topic):
            "“\(topic)” isn't a topic name. Topic names use only letters, numbers, - and _."
        }
    }
}
