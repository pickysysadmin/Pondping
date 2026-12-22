//
//  AlertedMessages.swift
//  Pondping
//

import Foundation

/// Which messages this device has already alerted for (#106, F-40de24b780).
///
/// The relay is open and forwards a poll ID as often as it's asked, so anyone
/// who knows a topic's address and a message's ID could sound that message
/// again, through the silent switch on a topic opted in to critical alerts.
/// The extension claims each message here before it lets it sound, and a
/// message that was claimed before is delivered silently.
///
/// Kept in the App Group defaults and not a column: being stored isn't being
/// alerted (the live stream often stores a message before its push arrives),
/// and the record has to outlive a row the reader deleted.
///
/// Shared with the Notification Service Extension, its only writer.
nonisolated struct AlertedMessages: Sendable {

    enum Claim: Sendable, Equatable {
        /// Recorded now: it may sound.
        case first
        /// It has alerted before: silent, never critical.
        case repeated
        /// The record couldn't be read or written. The message keeps its
        /// normal loudness, because losing an alert is worse than repeating
        /// one, but it's never critical: any doubt means not critical.
        case unknown
    }

    static let key = "ca.pickysysadmin.Pondping.push.alerted"

    /// Past this, the oldest are forgotten, and a replay of one still unread
    /// can alert once more. About 50 KB, which the extension can afford.
    static let limit = 1_000

    /// The system can run several pushes at once in one extension process.
    /// Without the lock, two copies of a push could both be first.
    private static let lock = NSLock()

    private let storage: any SettingsStoring

    init(storage: any SettingsStoring) {
        self.storage = storage
    }

    /// The App Group suite, or nil when the entitlement is missing.
    static func appGroup() -> AlertedMessages? {
        UserDefaults(suiteName: PondpingSchema.appGroupIdentifier)
            .map { AlertedMessages(storage: UserDefaultsSettingsStore(defaults: $0)) }
    }

    func contains(_ id: MessageID) -> Bool {
        Self.lock.withLock { entries().contains(Self.entry(id)) }
    }

    /// Records the message as alerted, and says whether it already was.
    func claim(_ id: MessageID) -> Claim {
        Self.lock.withLock {
            let entry = Self.entry(id)
            var entries = entries()
            if entries.contains(entry) { return .repeated }
            entries.append(entry)
            let written = entries.suffix(Self.limit).joined(separator: ",")
            storage.setString(written, forKey: Self.key)
            return storage.string(forKey: Self.key) == written ? .first : .unknown
        }
    }

    /// Oldest first.
    private func entries() -> [String] {
        (storage.string(forKey: Self.key) ?? "").split(separator: ",").map(String.init)
    }

    /// With the subscription, so one server can't silence another's message by
    /// reusing its ID. A poll ID is alphanumeric (`PushPayload`), so it can't
    /// hold a separator.
    private static func entry(_ id: MessageID) -> String {
        "\(id.subscriptionID.uuidString)/\(id.ntfyID)"
    }
}
