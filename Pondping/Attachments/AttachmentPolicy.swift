//
//  AttachmentPolicy.swift
//  Pondping
//

import Foundation

// What gets downloaded, and when (#10). Pure values and one pure function, so
// the decisions are tested without a network or a store, and so the
// Notification Service Extension (#12) can make the same call from its own
// process.

/// When attachments download by themselves. A tap on Download always works,
/// whatever this says.
nonisolated enum AttachmentDownloadPolicy: String, CaseIterable, Sendable {
    case always
    /// Not on a cellular, hotspot or Low Data Mode connection. Enforced by
    /// `URLRequest.allowsExpensiveNetworkAccess` and
    /// `allowsConstrainedNetworkAccess`, so the system decides what counts,
    /// rather than a path monitor whose answer can be stale by the time the
    /// request starts. On a Mac that means anything but a tethered phone.
    case wifiOnly
    case never

    var title: String {
        switch self {
        case .always: "Always"
        case .wifiOnly: "Wi-Fi Only"
        case .never: "Never"
        }
    }
}

/// The largest file that downloads by itself.
nonisolated enum AttachmentSizeLimit: String, CaseIterable, Sendable {
    case mb5
    /// ntfy's own default `attachment-file-size-limit`, so out of the box
    /// everything a stock server accepts downloads.
    case mb15
    case mb50
    case unlimited

    var bytes: Int64? {
        switch self {
        case .mb5: 5_000_000
        case .mb15: 15_000_000
        case .mb50: 50_000_000
        case .unlimited: nil
        }
    }

    var title: String {
        switch self {
        case .mb5: "5 MB"
        case .mb15: "15 MB"
        case .mb50: "50 MB"
        case .unlimited: "No Limit"
        }
    }
}

nonisolated struct AttachmentPreferences: Sendable, Equatable {
    var policy: AttachmentDownloadPolicy = .always
    var sizeLimit: AttachmentSizeLimit = .mb15
}

/// Whether an attachment lives on the subscription's own server.
nonisolated enum AttachmentOrigin: Sendable, Equatable {
    /// `<server>/file/…`: a file the publisher uploaded to the reader's server.
    case server
    /// A link the publisher attached (`X-Attach: https://…`), on a host the
    /// publisher chose.
    case external(host: String)

    /// Compares scheme, host and port with the address the server was added
    /// under, and with the `base-url` it reported, since ntfy builds file URLs
    /// from `base-url`. Exact, not a suffix match: `files.ntfy.example` isn't
    /// `ntfy.example`.
    static func of(_ url: URL, serverAddresses: [String]) -> AttachmentOrigin {
        let candidate = Authority(url)
        for address in serverAddresses {
            if let server = URL(string: address).map(Authority.init), server == candidate, server.host != nil {
                return .server
            }
        }
        return .external(host: url.host(percentEncoded: false) ?? url.absoluteString)
    }

    private struct Authority: Equatable {
        let scheme: String?
        let host: String?
        let port: Int?

        init(_ url: URL) {
            scheme = url.scheme?.lowercased()
            // Case-insensitive, and a rooted FQDN's trailing dot is the same
            // name (Pondscroll's `FaviconLoader.matches`).
            var host = url.host(percentEncoded: false)?.lowercased()
            if host?.hasSuffix(".") == true { host?.removeLast() }
            self.host = host
            port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
        }
    }
}

/// Why an attachment isn't being downloaded by itself.
nonisolated enum AttachmentSkipReason: Sendable, Equatable {
    case alreadyDownloaded
    /// The server's copy is gone and there's no local one.
    case expired
    /// Hosted by a third party. Fetching it by itself would tell that host
    /// the reader's address and when they're online, for every message,
    /// so it waits for a tap. Decided for #10.
    case external(host: String)
    case policyIsNever
    case overSizeLimit
    /// Downloaded once, then removed by the attachment retention setting
    /// (#11). Not fetched again by itself, or every prune would be undone by
    /// the next sweep while the server still has the file.
    case agedOut
}

nonisolated enum AttachmentDecision: Sendable, Equatable {
    /// `allowsExpensiveNetwork` false means Wi-Fi only. `maxBytes` nil means
    /// no cap beyond what the device can hold.
    case download(allowsExpensiveNetwork: Bool, maxBytes: Int64?)
    case skip(AttachmentSkipReason)
}

nonisolated enum AttachmentPolicy {

    /// Whether to download, and on what terms.
    ///
    /// - Parameters:
    ///   - hasLocalCopy: whether the file is on disk now, not only whether
    ///     the store has a path for it.
    ///   - isUserInitiated: a tap on Download. It overrides the policy, the
    ///     size cap and the external-host rule, since the reader chose this
    ///     file. It doesn't override expiry: a server that has dropped the file
    ///     answers 404.
    ///   - isAgedOut: the message is past the attachment retention setting
    ///     (`RetentionRules.attachmentHasAgedOut`, #11). A tap still
    ///     downloads it, and the next prune removes it again.
    static func decide(
        _ attachment: AttachmentSnapshot,
        hasLocalCopy: Bool,
        origin: AttachmentOrigin,
        preferences: AttachmentPreferences,
        now: Date,
        isUserInitiated: Bool = false,
        isAgedOut: Bool = false
    ) -> AttachmentDecision {
        if hasLocalCopy { return .skip(.alreadyDownloaded) }
        if isExpired(attachment, now: now) { return .skip(.expired) }
        if isUserInitiated { return .download(allowsExpensiveNetwork: true, maxBytes: nil) }
        if isAgedOut { return .skip(.agedOut) }
        if case .external(let host) = origin { return .skip(.external(host: host)) }

        let maxBytes = preferences.sizeLimit.bytes
        switch preferences.policy {
        case .never:
            return .skip(.policyIsNever)
        case .always, .wifiOnly:
            // An unknown size passes here. The cap is enforced again while
            // the bytes arrive (`AttachmentFetcher`), so a missing or lying
            // `size` can't get past it.
            if let size = attachment.size, let maxBytes, size > maxBytes {
                return .skip(.overSizeLimit)
            }
            return .download(allowsExpensiveNetwork: preferences.policy == .always, maxBytes: maxBytes)
        }
    }

    /// The server's copy has expired. An attachment with no `expires` (an
    /// external link) never expires as far as the app can tell.
    static func isExpired(_ attachment: AttachmentSnapshot, now: Date) -> Bool {
        attachment.expires.map { $0 <= now } ?? false
    }
}
