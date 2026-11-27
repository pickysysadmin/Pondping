//
//  SyncProblem.swift
//  Pondping
//

import Foundation

/// Why a server or topic isn't syncing, in the words the sidebar uses (#6).
///
/// The issue asks for three cases to be told apart: auth failure, an
/// unreachable server and TLS. Each needs a different fix (the credentials,
/// the network, the server's certificate), so they're classified here rather
/// than shown as `localizedDescription`, which for a `URLError` is often
/// "The operation couldn't be completed."
nonisolated enum SyncProblem: Error, Sendable, Equatable {
    /// 401: the server refused the credentials (or wants some). Affects every
    /// topic on the server.
    case unauthorized
    /// 403: signed in (or anonymous), but not allowed to read this topic.
    /// Affects one topic, so sync carries on with the others.
    case forbidden
    /// DNS, refused connection, timeout, no network.
    case unreachable
    /// The certificate was untrusted, expired, for another host, or the
    /// handshake failed.
    case tls
    /// Plain `http://` to a host that isn't on the local network. ATS refuses
    /// it, and Pondping only exempts local addresses (#6).
    case insecureConnection
    /// Anything else: a 5xx, a page that isn't ntfy, a bad topic.
    case other(String)

    init(_ error: any Error) {
        if let problem = error as? SyncProblem {
            self = problem
            return
        }
        if let ntfy = error as? NtfyError {
            switch ntfy {
            case .unauthorized(let status): self = status == 403 ? .forbidden : .unauthorized
            default: self = .other(ntfy.localizedDescription)
            }
            return
        }
        guard let url = error as? URLError else {
            self = .other(error.localizedDescription)
            return
        }
        switch url.code {
        case .appTransportSecurityRequiresSecureConnection:
            self = .insecureConnection
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            self = .tls
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
             .timedOut, .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed,
             .cannotLoadFromNetwork:
            self = .unreachable
        case .userAuthenticationRequired, .userCancelledAuthentication:
            self = .unauthorized
        default:
            self = .other(url.localizedDescription)
        }
    }

    /// The short form, for a section header.
    var title: String {
        switch self {
        case .unauthorized: "Sign-in refused"
        case .forbidden: "Access refused"
        case .unreachable: "Can't reach server"
        case .tls: "Certificate problem"
        case .insecureConnection: "Needs HTTPS"
        case .other: "Sync failed"
        }
    }

    /// What to do about it.
    var detail: String {
        switch self {
        case .unauthorized:
            "The server refused these credentials. Check the username and password or the access token."
        case .forbidden:
            "This account isn't allowed to read this topic. Check its access on the server."
        case .unreachable:
            "The server didn't answer. Check the address and your network connection."
        case .tls:
            "The server's certificate isn't trusted. It may be self-signed, expired, or issued for another name."
        case .insecureConnection:
            "Plain http:// is only allowed for servers on your local network. Use https:// for this server."
        case .other(let message):
            message
        }
    }
}
