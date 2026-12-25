//
//  Stores.swift
//  Pondping
//

import Foundation

// The persistence seam (#4).
//
// Views, sync (#6) and the Notification Service Extension (#12) depend on these
// protocols, never on a `ModelContext`, as in Pondscroll. `SwiftDataStore`
// implements both, because unread counts and mark-all-read have to read
// subscriptions and messages in one context.

// MARK: - Servers and subscriptions

nonisolated protocol SubscriptionStore: Sendable {

    func servers() async throws -> [ServerSnapshot]
    func server(id: UUID) async throws -> ServerSnapshot?

    /// Adds a server, or returns the existing one with the same normalised
    /// address. Adding twice must not create two rows, because the Keychain
    /// holds one credential per address and both rows would share it.
    func addServer(
        _ baseURL: NtfyServerURL,
        authKind: ServerAuthKind,
        usesRelay: Bool
    ) async throws -> ServerSnapshot

    /// Records the server's own `base-url` from `/v1/config`, which topic
    /// hashes are computed with (#3).
    func setReportedBaseURL(_ reportedBaseURL: String?, serverID: UUID) async throws
    func setAuthKind(_ authKind: ServerAuthKind, serverID: UUID) async throws

    /// Deletes the server with its subscriptions and their messages. The
    /// Keychain item is the caller's to remove.
    @discardableResult
    func deleteServer(id: UUID) async throws -> RemovalResult

    /// Every subscription, in sidebar order.
    func subscriptions() async throws -> [SubscriptionSnapshot]
    func subscription(id: UUID) async throws -> SubscriptionSnapshot?

    /// `subscriptions()` as they are on disk now, whatever this store read
    /// before (#106). For the extension, which reads the mute state again
    /// after a fetch the server controls the length of, while the app may
    /// have changed it from another process.
    func currentSubscriptions() async throws -> [SubscriptionSnapshot]

    /// Adds a topic to a server, or returns the existing subscription to it. A
    /// new subscription goes to the end of the sidebar.
    ///
    /// `displayName` names only a subscription this call adds, so a link's or
    /// an account's name never replaces the reader's (X-91f6a6d93a,
    /// F-e44f590a26). In the same call, so nothing can subscribe between a
    /// check and the rename (#127).
    func addSubscription(topic: String, serverID: UUID, displayName: String?) async throws -> SubscriptionSnapshot

    /// Deletes the subscription and its messages.
    @discardableResult
    func deleteSubscription(id: UUID) async throws -> RemovalResult

    /// Sets the local name (ntfy-ios PR 50). Nil, or only whitespace, goes back
    /// to the topic.
    func rename(subscriptionID: UUID, to name: String?) async throws
    func setMuted(_ isMuted: Bool, subscriptionID: UUID) async throws
    /// A topic's own retention (#11), or nil for the app-wide setting.
    func setRetentionOverride(_ retention: MessageRetention?, subscriptionID: UUID) async throws

    /// Rewrites the sidebar order to match `ids`. Subscriptions it leaves out
    /// keep their relative order after the ones it names.
    func reorderSubscriptions(_ ids: [UUID]) async throws
}

extension SubscriptionStore {
    func addSubscription(topic: String, serverID: UUID) async throws -> SubscriptionSnapshot {
        try await addSubscription(topic: topic, serverID: serverID, displayName: nil)
    }
}

// MARK: - Messages

nonisolated protocol MessageStore: Sendable {

    /// Writes received messages in, deduplicated by ntfy id within the
    /// subscription. Non-`message` events are skipped.
    ///
    /// Read state and a downloaded attachment survive a re-delivery. That's what
    /// lets the app's stream and the extension's poll both write the same
    /// message without coordinating which got there first.
    ///
    /// An **update** (a new id whose `sequence_id` names a stored row, #6)
    /// rewrites that row in place under the new id, unread again, and is
    /// returned as new, so the extension shows it. A message older than the
    /// row its sequence already has is skipped, whichever path returned it
    /// (#99).
    ///
    /// - Parameter advancesSyncMarker: whether these messages move the
    ///   subscription's `since=` marker (`lastMessageID(for:)`). True for a
    ///   catch-up poll or the live stream, which deliver everything in order.
    ///   **False for the extension's single-message fetch** (`poll=1&id=`, #12):
    ///   if a push before this one was dropped, advancing past it would make
    ///   the next catch-up skip the dropped message for good.
    /// - Returns: the messages that weren't in the store before, and the
    ///   downloaded files the caller has to delete (#101).
    @discardableResult
    func upsert(
        _ messages: [NtfyMessage],
        subscriptionID: UUID,
        advancesSyncMarker: Bool
    ) async throws -> UpsertResult

    /// Newest first. A search lets other store work in between its chunks, and
    /// throws `CancellationError` if its task is cancelled (#124).
    func messages(matching query: MessageQuery) async throws -> [MessageSnapshot]
    func message(id: MessageID) async throws -> MessageSnapshot?

    /// `message(id:)` as it is on disk now, as `currentSubscriptions()` (#106).
    func currentMessage(id: MessageID) async throws -> MessageSnapshot?

    func unreadCounts() async throws -> UnreadCounts

    /// Unread messages at one priority across every topic, for a priority
    /// inbox (#41). Separate from `unreadCounts()`, which the badge, the menu
    /// bar extra and the extension call too: they'd pay for inboxes they
    /// never show.
    func unreadCount(priority: Int, includingMuted: Bool) async throws -> Int

    /// Marks messages read or unread, as the reader asked. A message that
    /// goes from unread to read also queues a clear for the server (#28), in
    /// the same save. One that goes back to unread drops its queued clear if
    /// it hasn't gone yet. ntfy has no "unclear", so unread stays on this
    /// device.
    func setRead(_ ids: [MessageID], _ isRead: Bool) async throws

    /// Whether each of `ids` is read, for those that are stored: a missing id
    /// has no entry. One call for the whole set of delivered notifications
    /// (#26), rather than one lookup each.
    func readStates(of ids: Set<MessageID>) async throws -> [MessageID: Bool]

    /// Each topic's newest message in `scope`, as Mark All as Read's cutoffs
    /// (#83). `includingMuted: false` leaves muted topics out, as a priority
    /// inbox that doesn't list them does. A topic with nothing in scope has
    /// no entry.
    ///
    /// Read when the reader could see the list, never at the mark: the
    /// cutoff is never `.now`, for the reason Pondscroll found, that a
    /// message arriving between the list drawing and the tap would be marked
    /// read unseen. For a server's menu (#62), merge each of its topics'
    /// `.subscription` cutoffs: `MessageScope` has no server case, and adding
    /// one would reach every switch over it for one menu item.
    ///
    /// They also carry the last row stored so far, because a time alone
    /// can't tell a message that arrives later in the same second (#140).
    func readCutoffs(in scope: MessageScope, includingMuted: Bool) async throws -> ReadCutoffs

    /// Marks every unread message in each topic of `cutoffs`, up to and
    /// including that topic's cutoff, read, and moves the topic's last-read
    /// marker forward to its newest message at or before it. Neither touches
    /// a message stored after the cutoffs were read (#140).
    ///
    /// Queues a clear for each message it marks (#28), as `setRead` does.
    ///
    /// In pages of light rows, saved page by page (#83): All Topics or a
    /// whole server can hold every topic's 10,000 messages, and one fetch of
    /// whole rows put all of them in memory (X-af035b97cf). A failure part
    /// way leaves the pages before it marked, each with its clears.
    ///
    /// In a priority inbox (#41) only that priority is marked, and a marker
    /// only moves as far as the newest message *of that priority*. Moving it
    /// to the topic's newest would put the topic's unread messages at other
    /// priorities behind the marker, as if read.
    func markAllRead(through cutoffs: ReadCutoffs) async throws

    /// The topic's last-read marker (#8), or nil if the reader has never
    /// reached anything in it.
    func lastReadMarker(for subscriptionID: UUID) async throws -> LastReadMarker?

    /// Moves each subscription's last-read marker forward to the newest of
    /// these messages, by server time (#8). Never backward: scrolling back up
    /// or opening an old message isn't "I've read less". Ids no longer in the
    /// store are skipped, and read state isn't touched.
    func advanceLastRead(to ids: [MessageID]) async throws

    /// Acts on `message_delete` (#6): removes the messages in these sequences
    /// published at or before each one's time in `deletedAt`, the event's
    /// server time. Several at once, so a poll full of deletes isn't a save
    /// apiece (#105). A replayed
    /// delete leaves a message republished since (#99).
    /// The attachment files they orphan are the caller's, as with `prune`.
    @discardableResult
    func deleteMessages(deletedAt: [String: Date], subscriptionID: UUID) async throws -> RemovalResult

    /// The reader deletes messages (#42). Each leaves a `DeletedMessage`
    /// tombstone in the same save, so neither a catch-up nor a push brings it
    /// back, and with `sendsToServer` the tombstone also queues a server
    /// delete, sent once the undo window has passed.
    ///
    /// Comes back with the rows whole, for `restore(_:)`. The attachment
    /// files stay until the caller removes them (`DeletedMessages.removal`),
    /// so an undo has them to point to.
    func deleteMessages(_ ids: [MessageID], sendsToServer: Bool) async throws -> DeletedMessages

    /// Undoes `deleteMessages(_:sendsToServer:)`: the rows come back as they
    /// were, and their tombstones go, queued server delete and all. A record
    /// whose sequence has a row again (an update arrived in between) is
    /// skipped, so an undo never makes a sequence two rows. Not one whose
    /// sequence already held others when it was deleted (#124).
    func restore(_ deleted: DeletedMessages) async throws

    /// Server deletes to send (#42), newest message first, for messages
    /// deleted before `deletedBefore`: the end of the undo window. None from
    /// the `excluding` subscriptions: their server asked to be tried later
    /// (#72), and the rest of the queue mustn't wait behind them.
    func pendingDeletes(deletedBefore: Date, limit: Int, excluding: Set<UUID>) async throws -> [PendingDeleteSnapshot]

    /// Marks server deletes as done with: sent, refused for good, or no longer
    /// wanted. The tombstones stay until the sync marker passes them. Only
    /// these exact ones: a newer delete of the same sequence stays queued
    /// (#123).
    func finishPendingDeletes(_ deletes: [PendingDeleteSnapshot]) async throws

    /// Forgets every queued server delete, for when Sync Deletes with Server
    /// is switched off. The tombstones stay.
    func removeAllPendingDeletes() async throws

    /// Acts on `message_clear` (#6). ntfy sends it when a notification is
    /// dismissed elsewhere, which for a reader means "seen", so it marks the
    /// messages read. The last-read marker stays put: that's where the reader
    /// got to here, not on another device.
    ///
    /// It **doesn't** queue a clear (#28). The server already knows, and
    /// sending the clear back would bounce every read between devices.
    ///
    /// `clearedAt` has each sequence's clear, by the server's time. A row the
    /// reader marked unread at or after that stays unread
    /// (#34). ntfy has no "unclear", and its cache hands the same clear back
    /// on every `since=` poll until a newer message moves the marker past it,
    /// so without this a pull-to-refresh undid the reader's unread. A clear
    /// sent after the unread, from any device, still wins.
    ///
    /// A row whose message is newer than its clear stays unread too (#99):
    /// the clear was for what the sequence held before.
    ///
    /// Returns whether it marked anything, so sync can leave the panes alone
    /// when it didn't: every read this device sends comes back as a clear for
    /// a row that's already read (#136).
    @discardableResult
    func markRead(clearedAt: [String: Date], subscriptionID: UUID) async throws -> Bool

    /// The reads still to be sent as clears (#28), for messages newest first,
    /// none from the `excluding` subscriptions (#72, as `pendingDeletes`).
    func pendingClears(limit: Int, excluding: Set<UUID>) async throws -> [PendingClearSnapshot]

    /// Whether this exact clear or delete is still queued, asked just before
    /// it's sent (#123). Sees what the extension has stored meanwhile.
    func isQueued(_ item: OutboxItem) async throws -> Bool

    /// Forgets queued clears: sent, refused for good, or no longer wanted.
    /// Only these exact ones, as `finishPendingDeletes`.
    func removePendingClears(_ clears: [PendingClearSnapshot]) async throws

    /// Forgets every queued clear, for when read sync is switched off (#28).
    func removeAllPendingClears() async throws

    /// Records a downloaded attachment (#10), relative to the App Group
    /// container, or clears it with nil.
    ///
    /// Only while the row still has `attachmentURL`. A download takes a
    /// while, and an update can replace the message's attachment in the
    /// meantime. The path would then describe a file the message no longer
    /// has, so nothing is written and this returns false, and the caller
    /// deletes the file it just downloaded.
    @discardableResult
    func setAttachmentLocalPath(_ path: String?, id: MessageID, attachmentURL: String) async throws -> Bool

    /// Which of these messages are still stored (#126): the downloader drops
    /// what it remembers about the rest.
    func existingMessageIDs(_ ids: [MessageID]) async throws -> Set<MessageID>

    /// One page of the messages with an attachment that isn't downloaded and
    /// hasn't expired on the server, newest first: the queue for
    /// `AttachmentDownloader`. Read `limit` rows from `offset` (#82): the
    /// queue keeps every external link for good, so it has no useful bound
    /// to read it whole by. Only `subscriptionIDs`' messages, or every topic's
    /// with nil: each server has a sweep of its own (#114).
    func messagesAwaitingAttachment(
        in subscriptionIDs: Set<UUID>?, now: Date, offset: Int, limit: Int
    ) async throws -> PendingAttachmentPage

    /// Every stored `attachmentLocalPath`, so files nothing points to can be
    /// found and deleted.
    func attachmentLocalPaths() async throws -> Set<String>

    /// Clears these stored paths, from every row that still has one, so the
    /// download queue takes those rows again (#82, X-1eaebd1f08). For paths
    /// whose file is missing: the queue is "path is nil", so a row that kept
    /// the path of a lost file was never fetched again.
    func clearAttachmentLocalPaths(_ paths: Set<String>) async throws

    /// The id to resume `since=` polling from: the newest message ever received
    /// for the subscription, whether or not it's still stored, or the event a
    /// poll was cut short at (`resumeSync(after:subscriptionID:)`).
    func lastMessageID(for subscriptionID: UUID) async throws -> String?

    /// Makes the next `since=` poll start after `event`, the last one of a poll
    /// that was cut short (#100, X-d372aefb08). `upsert` moves the marker only
    /// for messages, so a cut poll of nothing but deletes and clears left it
    /// where it was, and every catch-up fetched the same ones again.
    ///
    /// Only for a poll cut short. A complete one repeats its few deletes and
    /// clears harmlessly (`docs/notes/19-read-sync.md`).
    ///
    /// Moves the id and not the marker's time, which says how far *messages*
    /// got: `upsert`'s floor, the tombstones and the sidebar's Recent Activity
    /// all read it. Does nothing for an event older than that time.
    func resumeSync(after event: NtfyMessage, subscriptionID: UUID) async throws

    /// Applies retention (#11). For each subscription, deletes messages older
    /// than its cutoff (its override, or the app-wide setting), by the
    /// server's `time`, and only read ones when `rules.keepsUnread`. Then
    /// clears the downloaded file of every surviving message older than the
    /// attachment cutoff. The paths of every file this orphans come back in
    /// the result, for the caller to delete: the store never touches files.
    /// Each topic is then trimmed to `rules.messagesPerTopic`, as `trim` does,
    /// which catches what the extension stored while the app was closed.
    ///
    /// Also deletes what belongs to no topic any more (#103): the extension
    /// can store a push in the moment its topic is being removed.
    @discardableResult
    func prune(_ rules: RetentionRules, now: Date) async throws -> RemovalResult

    /// Keeps a topic to about its newest `limit` messages (#52): the oldest
    /// read ones go first, then the oldest unread ones if it's still over.
    /// Messages that share the boundary's second all stay, so a topic can sit
    /// a few over. Sync calls it after each write, because retention's
    /// default of Never deletes nothing. The orphaned files are the caller's.
    @discardableResult
    func trim(subscriptionID: UUID, keeping limit: Int) async throws -> RemovalResult

    /// Settings' "Delete All Read Now" (#11): every read message in every
    /// topic, whatever its age or the topic's override.
    @discardableResult
    func deleteAllRead() async throws -> RemovalResult

    /// How many messages each subscription holds, for Settings' Storage
    /// section. Every subscription is present, with zero if it's empty.
    func messageCounts() async throws -> [UUID: Int]
}

extension MessageStore {
    func setRead(_ id: MessageID, _ isRead: Bool) async throws {
        try await setRead([id], isRead)
    }

    /// The whole queue, whichever server each row is for.
    func pendingClears(limit: Int) async throws -> [PendingClearSnapshot] {
        try await pendingClears(limit: limit, excluding: [])
    }

    /// The whole queue, whichever server each row is for.
    func pendingDeletes(deletedBefore cutoff: Date, limit: Int) async throws -> [PendingDeleteSnapshot] {
        try await pendingDeletes(deletedBefore: cutoff, limit: limit, excluding: [])
    }
}
