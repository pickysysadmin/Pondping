//
//  SameOriginRedirect.swift
//  Pondping
//

import Foundation

/// The one redirect rule for requests whose destination was checked before
/// they were sent (#50).
///
/// A check on the first URL means nothing if `URLSession` then follows a 3xx
/// wherever it points. Three paths depended on that check and only one held:
/// - an automatic attachment download is allowed because the file is on the
///   server's own origin (I14), but without credentials a redirect took it to
///   any host, with no tap (F-a5c5535d99, F-3ddd8f45bc);
/// - a download with credentials already refused, so `Authorization` couldn't
///   follow (I15);
/// - a confirmed `http` action told the reader its host, and a 307 or 308
///   resent the publisher's method and body to another one, a LAN device
///   included (F-c4924de193).
///
/// So a redirect is followed only on the first URL's scheme, host and port,
/// compared as `AttachmentOrigin` compares them (case, trailing dot, default
/// ports). Refusing hands the 3xx back to the caller, which reports it.
nonisolated enum SameOriginRedirect {

    /// Whether a redirect from `origin` to `target` stays on its origin.
    static func allows(_ target: URL?, from origin: URL) -> Bool {
        guard let target else { return false }
        // The origin alone, not `AttachmentOrigin.of`, which since #68 also
        // requires ntfy's file route.
        return AttachmentOrigin.isSameOrigin(target, as: origin.absoluteString)
    }

    /// `allows`, or, when `upgradingToHTTPS`, an `http` origin moved to
    /// `https` on the same host and port (#69).
    ///
    /// `NtfyClient` used to follow every redirect without credentials, so an
    /// `http` address a server upgrades to `https` kept working. That let a
    /// server send the app's polls and stream, and the extension's
    /// poll-by-ID, to any host, a LAN one included, with no tap
    /// (F-6232a3b47f; W5, I8). The upgrade is the one move off the origin
    /// worth keeping, and it reaches only the host the reader added. The
    /// ports match when they're equal, or when both are their scheme's
    /// default (80 to 443), which is what an upgrade looks like.
    static func allows(_ target: URL?, from origin: URL, upgradingToHTTPS: Bool) -> Bool {
        if allows(target, from: origin) { return true }
        guard upgradingToHTTPS, let target,
              origin.scheme?.lowercased() == "http", target.scheme?.lowercased() == "https",
              var downgraded = URLComponents(url: target, resolvingAgainstBaseURL: false)
        else { return false }
        downgraded.scheme = "http"
        if downgraded.port == 443 { downgraded.port = nil }
        guard let compared = downgraded.url else { return false }
        return allows(compared, from: origin)
    }
}

/// `SameOriginRedirect` as a task delegate, for `URLSession.bytes(for:delegate:)`.
/// Adapted from Pondscroll's `SameHostRedirectPolicy`.
nonisolated final class SameOriginRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {

    let origin: URL
    /// False follows every redirect: only for a tap with no credentials on an
    /// external link, where the reader chose the host and nothing of theirs
    /// goes with the request.
    let isEnforced: Bool
    /// Also follows an `http` origin's upgrade to `https` on its own host and
    /// port: `NtfyClient` without credentials (#69).
    let allowsHTTPSUpgrade: Bool

    init(origin: URL, isEnforced: Bool = true, allowsHTTPSUpgrade: Bool = false) {
        self.origin = origin
        self.isEnforced = isEnforced
        self.allowsHTTPSUpgrade = allowsHTTPSUpgrade
    }

    /// The completion-handler spelling, as in Pondscroll: the `async` form
    /// crashed SILGen emitting its Objective-C thunk.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let follows = !isEnforced
            || SameOriginRedirect.allows(request.url, from: origin, upgradingToHTTPS: allowsHTTPSUpgrade)
        completionHandler(follows ? request : nil)
    }
}
