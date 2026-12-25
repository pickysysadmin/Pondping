//
//  WebOrigin.swift
//  Pondping
//

import Foundation

/// The scheme, host and port a web address goes to, all three known (#121).
///
/// **Why a type.** Every audit found another spelling that one of the app's
/// comparisons missed (#49, #50, #68, #85, #98, #118). There were three, each
/// made from `URL`'s parts, where nil means both "absent" and "couldn't be
/// read". `URL.port` is nil for `:99999999999999999999`, so the app compared
/// it as 443, while URLSession connected to port 65535 with the reader's
/// sign-in (X-bf05050bb9). Here a part that can't be read means no origin.
///
/// This file is the only one that reads a port or compares a host
/// (`scripts/check-origin-rules.sh`).
///
/// **Not `Equatable`, on purpose.** An unreadable address has no origin, and
/// `WebOrigin(a) == WebOrigin(b)` would call two of those the same, because
/// nil equals nil. `isSame(as:)` can't.
nonisolated struct WebOrigin: Sendable, CustomStringConvertible {

    enum Scheme: String, Sendable {
        case http, https

        var defaultPort: Int { self == .https ? 443 : 80 }
    }

    let scheme: Scheme
    /// In lowercase, an international name as `xn--…`, an IPv6 address in its
    /// brackets, and without a rooted name's trailing dot.
    let host: String
    /// The scheme's own when the address gives none.
    let port: Int

    /// The most a DNS name can have. It also bounds what's shown and stored.
    static let maxHostLength = 253

    /// Nil unless each part is clear: `http` or `https`; a host with no empty
    /// label and no escape; and a port, if there's text for one, from 1 to
    /// 65535. URLSession wraps a larger one, so `:80000` goes to 14464.
    ///
    /// User info, the path and the rest aren't part of an origin, so they
    /// don't matter here.
    init?(_ address: String) {
        guard let components = URLComponents(string: address),
              let scheme = components.scheme.flatMap({ Scheme(rawValue: $0.lowercased()) }),
              // `encodedHost`, not `percentEncodedHost`, which escapes every
              // international name, even one written as `xn--…`.
              var host = components.encodedHost?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard Self.isClear(host) else { return nil }
        if let text = components.portText {
            // The length too: `:0…0443` can be as long as the address.
            guard text.utf8.count <= 5, let port = Int(text), (1...65535).contains(port) else { return nil }
            self.port = port
        } else {
            // `https://host:` as well. RFC 3986 calls that the default port,
            // and it's where URLSession goes.
            port = scheme.defaultPort
        }
        self.scheme = scheme
        self.host = host
    }

    init?(_ url: URL) {
        self.init(url.absoluteString)
    }

    /// An escape would give one host two spellings, and hide line breaks from
    /// the reader. Only the `%25` before a link-local IPv6 address's zone
    /// (`[fe80::1%25en0]`) may stay, and the zone must be a plain interface
    /// name (#98, X-486c11c426).
    private static func isClear(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= maxHostLength, host.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
        guard host.hasPrefix("[") else {
            return !host.contains("%") && !host.split(separator: ".", omittingEmptySubsequences: false).contains("")
        }
        guard host.contains("%") else { return true }
        guard host.hasSuffix("]"), let mark = host.range(of: "%25") else { return false }
        let zone = host[mark.upperBound...].dropLast()
        return !host[..<mark.lowerBound].contains("%") && !zone.isEmpty && zone.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A)  // 0-9, a-z
                || byte == 0x2D || byte == 0x2E || byte == 0x5F                // - . _
        }
    }

    // MARK: - Comparing

    var hasDefaultPort: Bool { port == scheme.defaultPort }

    /// False for nil, an address that couldn't be read.
    func isSame(as other: WebOrigin?) -> Bool {
        guard let other else { return false }
        return scheme == other.scheme && host == other.host && port == other.port
    }

    /// Whether `target` is this `http` origin moved to `https` on the same
    /// host, and on the same port or from 80 to 443 (#69).
    func isUpgraded(to target: WebOrigin?) -> Bool {
        guard let target, scheme == .http, target.scheme == .https, host == target.host else { return false }
        return port == (target.hasDefaultPort ? Scheme.http.defaultPort : target.port)
    }

    /// ntfy.sh on any scheme and port (#85): it never forwards to the relay.
    var isNtfySH: Bool { host == "ntfy.sh" }

    /// Names what belongs to this origin on this device (#119).
    ///
    /// **Changing how it's written forgets every alert record**, and a message
    /// that already alerted could be critical again. That's why an
    /// international host is escaped here and nowhere else.
    var recordName: String {
        let escaped = URLComponents(string: "https://\(host)")?.percentEncodedHost ?? host
        return "\(scheme.rawValue)://\(escaped):\(port)"
    }

    // MARK: - Showing

    /// The most of a host that's shown. At the largest text size an iPhone fits
    /// about nine wide letters on a line, and 64 of them pushed the end off
    /// the screen in Add Server.
    static let maxShownHost = 40

    /// Where a request goes, for the reader to decide by: the host, with
    /// `http://` and the port when they aren't the usual ones.
    ///
    /// **A long host loses its beginning, never its end.** The end says whose
    /// it is, and whoever wrote the address chose the beginning:
    /// `ntfy.example.com.….evil.example` (X-fbc5a0268c). A layout that cuts
    /// this to fit must keep the end too (`.truncationMode(.head)`).
    var shown: String { (scheme == .http ? "http://" : "") + shownAuthority }

    /// `shown` with `https://` as well, to tell two schemes apart.
    var shownAddress: String { scheme.rawValue + "://" + shownAuthority }

    var description: String { shown }

    private var shownAuthority: String { Self.end(of: host) + (hasDefaultPort ? "" : ":\(port)") }

    /// `address` with a place to wrap between its last colon and the port, for
    /// drawing where it can take two lines (#134). Text has no other place to
    /// break an address, so at the largest text size `ntfy.example:8443` came
    /// out as `:844` and `3`, which reads as port 844.
    ///
    /// **Only for a `Text`.** The zero-width space is part of the string, so
    /// VoiceOver, copying, identifiers and comparisons take the address as it
    /// is. The app puts the break before a port and nowhere else: whoever
    /// wrote the address can't choose where it goes (G5).
    static func breakingBeforePort(_ address: String) -> String {
        guard let colon = address.lastIndex(of: ":") else { return address }
        let port = address[address.index(after: colon)...]
        // Not an IPv6 address's last group, which ends in a bracket, and not
        // the colon after a scheme.
        guard !port.isEmpty, port.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return address }
        return address[...colon] + "\u{200B}" + port
    }

    fileprivate static func end(of host: String) -> String {
        guard host.count > maxShownHost else { return host }
        // Not "….evil.example", when the cut falls on a dot.
        return "…" + host.suffix(maxShownHost).drop { $0 == "." }
    }
}

nonisolated extension URLComponents {
    /// The port as written, or nil without one. `port` is nil as well when the
    /// number is too large for an `Int`.
    var portText: String? {
        guard let string, let range = rangeOfPort else { return nil }
        return String(string[range])
    }
}

nonisolated extension URL {
    /// `WebOrigin.shown`, and something honest for a link that has no origin:
    /// another scheme's host, or one with its escapes left in. Decoded, a
    /// publisher's `nas.local%0A%0A.evil.example` showed a host the reader
    /// knows and pushed the real one out of view (#98). Nil without a host.
    var shownDestination: String? {
        if let origin = WebOrigin(self) { return origin.shown }
        guard let components = URLComponents(string: absoluteString),
              let host = components.encodedHost, !host.isEmpty else { return nil }
        let isHTTP = components.scheme?.lowercased() == "http"
        // Cut too: digits without end would push the host out of view.
        let port = components.portText.map { $0.count > 5 ? ":\($0.prefix(5))…" : ":\($0)" } ?? ""
        return (isHTTP ? "http://" : "") + WebOrigin.end(of: host) + port
    }
}
