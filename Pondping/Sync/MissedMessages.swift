//
//  MissedMessages.swift
//  Pondping
//

import Foundation
import Observation

/// The topics whose server said it left out the oldest messages of a catch-up
/// (`NtfyPollBatch.droppedOldest`, #109), until the reader dismisses the notice.
///
/// Those messages can't be fetched: `since=` has no upper end, so every poll
/// gets the same newest 10 MB. Someone who may only publish could use that to
/// push an earlier alert out of reach while the app is closed, and nothing
/// showed it. All Pondping can do is say so.
///
/// Saved, because the server says it once. The marker moves to the newest
/// message and the next poll is complete, and the one that wasn't may have been
/// a background refresh nobody saw. In the settings store rather than on
/// `Subscription`, as `ServerTime`'s marks are: only the app reads it, and a
/// column would need a new schema version.
@MainActor
@Observable
final class MissedMessages {

    /// `Subscription.id`s.
    private(set) var topics: Set<UUID>
    @ObservationIgnored private let storage: (any SettingsStoring)?

    /// Without `storage`, the notices last as long as this does.
    init(storage: (any SettingsStoring)? = nil) {
        self.storage = storage
        topics = Set(
            storage?.string(forKey: Self.key)?
                .split(separator: ",").compactMap { UUID(uuidString: String($0)) } ?? []
        )
    }

    func note(_ subscriptionID: UUID) {
        set(topics.union([subscriptionID]))
    }

    func dismiss(_ subscriptionID: UUID) {
        set(topics.subtracting([subscriptionID]))
    }

    /// Forgets topics the reader has unsubscribed from.
    func retain(_ subscriptionIDs: Set<UUID>) {
        set(topics.intersection(subscriptionIDs))
    }

    /// Writes only a change, so views and the defaults aren't touched by every
    /// refresh.
    private func set(_ new: Set<UUID>) {
        guard new != topics else { return }
        topics = new
        storage?.setString(new.isEmpty ? nil : new.map(\.uuidString).sorted().joined(separator: ","), forKey: Self.key)
    }

    private static let key = "sync.missedMessages"
}
