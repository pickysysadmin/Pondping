//
//  NtfyError.swift
//  Pondping
//

import Foundation

/// Every failure the ntfy layer produces (#3).
///
/// Flat, like Pondscroll's `GReaderError`. The UI only needs to tell "fix your
/// address or credentials" apart from "the network is having a bad day", and
/// `NtfySubscription` only needs `isRetryable`.
nonisolated enum NtfyError: Error, Equatable, Sendable {

    /// The address couldn't be parsed, had no host, or had a path, query or
    /// fragment. ntfy can't be hosted on a sub-path.
    case invalidServerURL(String)

    /// Not a valid ntfy topic name (`^[-_A-Za-z0-9]{1,64}$`). Checked before a
    /// request is built, because a `/` or `?` in a topic would change which
    /// URL is requested.
    case invalidTopic(String)

    /// 401 or 403: the credentials are wrong, or this user can't read the topic.
    case unauthorized(status: Int)

    /// 403 with ntfy's code 40303 (2.41+): the account has to accept the
    /// server's terms of service before it can read or write any topic (#145).
    case termsNotAccepted

    /// Any other non-2xx response.
    case httpFailure(status: Int)

    /// The response wasn't HTTP, or a stream line was too long to be a message.
    case malformedResponse(String)

    /// The stream ended without an error. A server restart does this.
    case streamEnded

    /// The app fell behind a stream: more lines arrived than
    /// `NtfyClient.streamBufferLimit` while sync was still storing earlier
    /// ones (#70). The connection is closed rather than buffering without
    /// limit, and `NtfySubscription` reconnects from the last message it
    /// handed on, so nothing is lost.
    case streamOverflow

    /// Retrying the same request can succeed. A refused credential or a 4xx
    /// can't, and retrying one would just hammer the server.
    var isRetryable: Bool {
        switch self {
        case .invalidServerURL, .invalidTopic, .unauthorized, .termsNotAccepted:
            false
        case .httpFailure(let status):
            status >= 500 || status == 408 || status == 429
        case .malformedResponse, .streamEnded, .streamOverflow:
            true
        }
    }
}

extension NtfyError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalidServerURL(let string):
            "\"\(string)\" isn't a valid ntfy server address."
        case .invalidTopic(let topic):
            "\"\(topic)\" isn't a valid topic name. Use up to 64 letters, digits, - and _."
        case .unauthorized:
            "The server refused these credentials for this topic."
        case .termsNotAccepted:
            "The server needs this account to accept its terms of service."
        case .httpFailure(let status):
            "The server returned an error (HTTP \(status))."
        case .malformedResponse(let detail):
            "The server sent a response Pondping couldn't read: \(detail)"
        case .streamEnded:
            "The server closed the connection."
        case .streamOverflow:
            "The server sent messages faster than Pondping could store them."
        }
    }
}
