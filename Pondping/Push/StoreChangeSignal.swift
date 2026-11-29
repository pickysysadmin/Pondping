//
//  StoreChangeSignal.swift
//  Pondping
//

import Foundation
import notify

/// Tells the running app that the Notification Service Extension wrote to the
/// shared store (#12).
///
/// The two processes share the SwiftData file but not its change tracking, so
/// without this a message the extension stored stays out of the open app's
/// panes until something else reloads them (found in #4). A Darwin
/// notification carries no payload, so nothing about the message crosses
/// between processes except "look again".
///
/// The app also reloads whenever it comes to the front, which covers a
/// notification that arrived while it was suspended: Darwin notifications
/// aren't queued for a process that isn't running.
nonisolated enum StoreChangeSignal {

    static let name = "ca.pickysysadmin.Pondping.storeDidChange"

    /// From the extension, after a write.
    static func post() {
        notify_post(name)
    }

    /// Calls `handler` on the main queue for every `post()`, until the token is
    /// cancelled with `stopObserving(_:)`.
    static func observe(_ handler: @escaping @MainActor () -> Void) -> Int32? {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        return status == NOTIFY_STATUS_OK ? token : nil
    }

    static func stopObserving(_ token: Int32) {
        notify_cancel(token)
    }
}
