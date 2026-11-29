//
//  PushPayload.swift
//  Pondping
//

import Foundation

/// What the Pondping relay puts in an APNs payload next to `aps` (#12):
/// `{"hash": "<64 hex>", "poll_id": "<12 chars>"}`. See the relay's
/// `docs/API.md`, "APNs payload".
///
/// Shared with the Notification Service Extension, which is the only reader.
/// Both fields are checked against the relay's own rules before anything is
/// done with them: the poll ID goes into a query string to the user's own
/// server, and a payload that isn't the relay's shape is left as the generic
/// "New message" rather than guessed at.
nonisolated struct PushPayload: Sendable, Equatable {
    let hash: String
    let pollID: String

    init?(userInfo: [AnyHashable: Any]) {
        guard let hash = userInfo["hash"] as? String,
              let pollID = userInfo["poll_id"] as? String,
              Self.isTopicHash(hash),
              Self.isPollID(pollID)
        else { return nil }
        self.hash = hash
        self.pollID = pollID
    }

    /// 64 lowercase hex characters, which is what `NtfyTopicHash` produces
    /// and the relay accepts.
    static func isTopicHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    /// An ntfy message ID: 12 characters from `[A-Za-z0-9]`, as the relay
    /// enforces for `X-Poll-ID`.
    static func isPollID(_ value: String) -> Bool {
        value.utf8.count == 12 && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
        }
    }
}
