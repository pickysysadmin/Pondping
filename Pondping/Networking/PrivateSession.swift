//
//  PrivateSession.swift
//  Pondping
//

import Foundation

nonisolated extension URLSession {

    /// The one way Pondping makes a session (#97): no cookies, no cache and no
    /// credential storage, on disk or in memory.
    ///
    /// `NtfyClient` used `.shared`, which wrote each response, and the request
    /// with its `Authorization` header, to `Cache.db` in the app's Caches
    /// folder. Ephemeral alone isn't enough either: it keeps all three in
    /// memory for the session's life, which for a static session is the whole
    /// app run. Each session used to turn them off for itself, and each
    /// missed something, so it's done once here.
    /// `scripts/check-network-rules.sh` fails on a session made elsewhere.
    ///
    /// A URL's own `user:password@` still answers that request's challenge
    /// without a credential storage. It just isn't kept for the next one.
    ///
    /// - Parameter configuration: carries the caller's timeouts. The three
    ///   stores are cleared whatever it held.
    static func keepingNothing(_ configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        // network-rule: the factory itself.
        return URLSession(configuration: configuration)
    }
}

/// Clears what builds before #97 left in the shared cache and cookie store:
/// message content and `Authorization` headers, which would otherwise outlive
/// the server they belong to.
nonisolated enum SharedSessionLeftovers {

    /// Runs at every launch rather than once behind a flag. Nothing of
    /// Pondping's uses either store now, so it's cheap and there's no state
    /// to get wrong.
    @concurrent
    static func purge(cache: URLCache = .shared, cookies: HTTPCookieStorage = .shared) async {
        cache.removeAllCachedResponses()
        cookies.removeCookies(since: .distantPast)
    }
}
