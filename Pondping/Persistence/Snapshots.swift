//
//  Snapshots.swift
//  Pondping
//

import Foundation

// Value copies of the `@Model` types, and what the store protocols trade in.
//
// SwiftData models are reference types bound to the `ModelContext` that vended
// them, and they aren't `Sendable`, so one can't cross the store actor's
// boundary under Swift 6. Passing a `PersistentIdentifier` instead would push
// refetching into every view. So the store reads inside its own context and
// returns these, as Pondscroll's does. (#4)

// MARK: - Server

nonisolated struct ServerSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let baseURL: String
    let reportedBaseURL: String?
    let authKind: ServerAuthKind
    let usesRelay: Bool

    /// The networking value, for building an `NtfyClient` or a topic hash.
    /// Nil only if a stored URL no longer normalises, which `addServer` makes
    /// impossible for rows it wrote.
    var ntfyServer: NtfyServer? {
        guard let url = try? NtfyServerURL(baseURL) else { return nil }
        var server = NtfyServer(baseURL: url)
        if let reportedBaseURL {
            server.config = NtfyServerConfig(baseURL: reportedBaseURL)
        }
        return server
    }

    /// The addresses an attachment URL must match to count as this server's
    /// own: the added address, plus the reported `base-url` only when it
    /// passes `NtfyServer.acceptedBaseURL` (#49). Own-server files download
    /// without a tap and get the reader's credentials, so a raw reported value
    /// here would send them to whatever host the server named.
    var serverAddresses: [String] {
        guard let url = try? NtfyServerURL(baseURL) else { return [baseURL] }
        return [baseURL, NtfyServer.acceptedBaseURL(reportedBaseURL, addedAs: url)].compactMap { $0 }
    }
}

// MARK: - Subscription

nonisolated struct SubscriptionSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let serverID: UUID
    let topic: String
    let customDisplayName: String?
    let sortOrder: Int
    let lastReadMessageID: String?
    let lastReadAt: Date?
    let retentionOverrideDays: Int?
    let isMuted: Bool
    /// When the newest message ever received arrived, by the server's clock.
    /// The sidebar's "recent activity" sort reads it (#5). It's the sync
    /// marker's time, not the newest stored row's, so a prune doesn't move a
    /// topic down the list.
    let newestMessageTime: Date?

    /// What the sidebar shows: the rename if there is one (ntfy-ios PR 50).
    var displayName: String { customDisplayName ?? topic }

    /// The topic's own retention, or nil for the app-wide setting (#11).
    var retentionOverride: MessageRetention? {
        retentionOverrideDays.map(MessageRetention.init(storedDays:))
    }
}

// MARK: - Message

/// A message's identity in the store. An ntfy id alone isn't enough, since two
/// servers can mint the same one.
nonisolated struct MessageID: Sendable, Hashable {
    let subscriptionID: UUID
    let ntfyID: String
}

nonisolated struct MessageSnapshot: Sendable, Identifiable, Hashable {
    let id: MessageID
    let sequenceID: String
    let time: Date
    let title: String?
    let body: String
    let isMarkdown: Bool
    let priority: Int
    let tags: [String]
    let click: String?
    let icon: String?
    let actions: [NtfyAction]
    let isRead: Bool
    let readAt: Date?
    let attachment: AttachmentSnapshot?

    var subscriptionID: UUID { id.subscriptionID }
    var ntfyID: String { id.ntfyID }
}

nonisolated struct AttachmentSnapshot: Sendable, Hashable {
    let name: String
    let type: String?
    let size: Int64?
    let expires: Date?
    let url: String
    /// Relative to the App Group container. Nil until #10 downloads it.
    let localPath: String?
}

/// Where the reader got to in one topic (#8): `Subscription.lastReadMessageID`
/// and the server time of that message.
nonisolated struct LastReadMarker: Sendable, Hashable {
    let messageID: String
    let time: Date

    /// Whether a message is "new since you last read". By time alone, because
    /// that survives the marker message being pruned. A message in the same
    /// second as the marker counts as already reached: ntfy ids have no order
    /// to break the tie with.
    func isNew(_ message: MessageSnapshot) -> Bool {
        message.time > time
    }
}

// MARK: - Queries and results

/// Which messages a fetch, count or mark-all-read covers.
nonisolated enum MessageScope: Sendable, Hashable {
    /// Every subscription: the global unread view.
    case all
    case subscription(UUID)
    /// Every subscription's messages at one ntfy priority, 1–5: a priority
    /// inbox under Unread (#41). An `Int` rather than `PriorityInbox`, so the
    /// store keeps trading in what it stores.
    case priority(Int)

    /// Whether the scope's messages come from more than one topic, so each
    /// row has to say which.
    var spansTopics: Bool {
        switch self {
        case .all, .priority: true
        case .subscription: false
        }
    }
}

nonisolated struct MessageQuery: Sendable, Hashable {
    var scope: MessageScope = .all
    var unreadOnly: Bool = false
    /// False leaves muted topics' messages out. A priority inbox does that
    /// unless the reader asks otherwise (#41). Unread doesn't, so the default
    /// is to include them.
    var includesMutedTopics: Bool = true
    /// Matched against the title and body, ignoring case and diacritics
    /// (ntfy-ios PR 60, #7). Blank means no search.
    var searchText: String?
    /// Newest first, as the list shows them. Applied after the search, so a
    /// match that sorts late isn't cut before the search sees it.
    var limit: Int?

    /// The search with its whitespace trimmed, or nil when there's nothing to
    /// search for.
    var normalizedSearchText: String? {
        let trimmed = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

nonisolated struct UnreadCounts: Sendable, Equatable {
    /// Absent rather than zero for a subscription with nothing unread.
    var bySubscription: [UUID: Int]
    /// Includes muted subscriptions. Whether the app badge does is for #12 and
    /// #13 to decide; `bySubscription` has what they need either way.
    var total: Int

    static let zero = UnreadCounts(bySubscription: [:], total: 0)

    func count(for subscriptionID: UUID) -> Int { bySubscription[subscriptionID] ?? 0 }
}

/// What a delete or prune removed, so the caller can delete the downloaded
/// attachment files too (#10, #11). The store never touches the file system.
nonisolated struct RemovalResult: Sendable, Equatable {
    var messageCount: Int = 0
    var attachmentLocalPaths: [String] = []
}

/// One request waiting in an outbox for the server (`OutboxSender`): a
/// sequence in a topic. The pair is also its identity in the store.
nonisolated struct OutboxItem: Sendable, Hashable {
    let subscriptionID: UUID
    let sequenceID: String
}

/// A read waiting to be sent as a clear (#28).
typealias PendingClearSnapshot = OutboxItem
/// A delete waiting to be sent to the server (#42).
typealias PendingDeleteSnapshot = OutboxItem

/// Messages the reader just deleted (#42), whole, so an undo can put them
/// back as they were.
///
/// Not `MessageSnapshot`s: a snapshot drops what the store keeps but the
/// views don't show (an unread row's `readAt`, the raw actions JSON, a
/// nameless attachment), and an undo has to restore the row, not a likeness.
/// Opaque outside the store.
nonisolated struct DeletedMessages: Sendable, Equatable {
    struct Record: Sendable, Equatable {
        let subscriptionID: UUID
        let ntfyID: String
        let sequenceID: String
        let time: Date
        let title: String?
        let body: String
        let isMarkdown: Bool
        let priority: Int
        let tags: [String]
        let click: String?
        let icon: String?
        let actionsJSON: Data?
        let isRead: Bool
        let readAt: Date?
        let attachmentName: String?
        let attachmentType: String?
        let attachmentSize: Int64?
        let attachmentExpires: Date?
        let attachmentURL: String?
        let attachmentLocalPath: String?

        var id: MessageID { MessageID(subscriptionID: subscriptionID, ntfyID: ntfyID) }
    }

    var records: [Record] = []

    var ids: [MessageID] { records.map(\.id) }
    var isEmpty: Bool { records.isEmpty }

    /// The downloaded files the delete orphans, for the caller to remove once
    /// the undo window has closed.
    var removal: RemovalResult {
        RemovalResult(messageCount: records.count, attachmentLocalPaths: records.compactMap(\.attachmentLocalPath))
    }
}

nonisolated enum PersistenceError: Error, Equatable {
    case subscriptionNotFound(UUID)
    case serverNotFound(UUID)
    case invalidTopic(String)
}

// MARK: - Mapping

nonisolated extension Server {
    var snapshot: ServerSnapshot {
        ServerSnapshot(
            id: id,
            baseURL: baseURL,
            reportedBaseURL: reportedBaseURL,
            authKind: authKind,
            usesRelay: usesRelay
        )
    }
}

nonisolated extension Subscription {
    var snapshot: SubscriptionSnapshot {
        SubscriptionSnapshot(
            id: id,
            serverID: serverID,
            topic: topic,
            customDisplayName: customDisplayName,
            sortOrder: sortOrder,
            lastReadMessageID: lastReadMessageID,
            lastReadAt: lastReadAt,
            retentionOverrideDays: retentionOverrideDays,
            isMuted: isMuted,
            newestMessageTime: newestMessageTime
        )
    }
}

nonisolated extension Message {

    /// Builds a row from a received message. Returns nil for anything that
    /// isn't a `message` event: control events aren't content, and deletes and
    /// clears act on other rows (#6).
    convenience init?(_ message: NtfyMessage, subscriptionID: UUID) {
        guard message.event == .message else { return nil }
        self.init(subscriptionID: subscriptionID, ntfyID: message.id, time: message.time)
        apply(message)
    }

    /// Copies the server's fields onto the row, leaving the local ones (read
    /// state, the downloaded attachment) alone. ntfy messages are immutable, so
    /// on a re-delivery this rewrites the same values. It exists so the app and
    /// the extension can both write a message without coordinating who did first.
    func apply(_ message: NtfyMessage) {
        sequenceID = message.effectiveSequenceID
        time = message.time
        title = message.title
        body = Self.decodedBody(message)
        isMarkdown = message.isMarkdown
        priority = message.effectivePriority
        tags = message.tags
        click = message.click
        icon = message.icon
        actionsJSON = message.actions.isEmpty ? nil : try? JSONEncoder().encode(message.actions)

        if let attachment = message.attachment {
            if attachmentURL != attachment.url {
                // A different file. The old download no longer describes it.
                attachmentLocalPath = nil
            }
            attachmentName = attachment.name
            attachmentType = attachment.type
            attachmentSize = attachment.size
            attachmentExpires = attachment.expires
            attachmentURL = attachment.url
        }
    }

    /// The server sends `encoding: base64` when the published body wasn't valid
    /// UTF-8. Decoded here if the bytes turn out to be text after all, so the
    /// store doesn't need to carry the encoding flag. Otherwise the raw base64
    /// is kept, which is at least what the official clients show.
    private static func decodedBody(_ message: NtfyMessage) -> String {
        let raw = message.message ?? ""
        guard message.isBase64Encoded,
              let data = Data(base64Encoded: raw),
              let text = String(data: data, encoding: .utf8) else { return raw }
        return text
    }

    var messageID: MessageID { MessageID(subscriptionID: subscriptionID, ntfyID: ntfyID) }

    /// Every column, for an undo of a delete (#42).
    var record: DeletedMessages.Record {
        DeletedMessages.Record(
            subscriptionID: subscriptionID,
            ntfyID: ntfyID,
            sequenceID: sequenceID,
            time: time,
            title: title,
            body: body,
            isMarkdown: isMarkdown,
            priority: priority,
            tags: tags,
            click: click,
            icon: icon,
            actionsJSON: actionsJSON,
            isRead: isRead,
            readAt: readAt,
            attachmentName: attachmentName,
            attachmentType: attachmentType,
            attachmentSize: attachmentSize,
            attachmentExpires: attachmentExpires,
            attachmentURL: attachmentURL,
            attachmentLocalPath: attachmentLocalPath
        )
    }

    /// The row a record came from, for an undo (#42).
    convenience init(_ record: DeletedMessages.Record) {
        self.init(
            subscriptionID: record.subscriptionID,
            ntfyID: record.ntfyID,
            sequenceID: record.sequenceID,
            time: record.time,
            title: record.title,
            body: record.body,
            isMarkdown: record.isMarkdown,
            priority: record.priority,
            tags: record.tags,
            click: record.click,
            icon: record.icon,
            actionsJSON: record.actionsJSON,
            isRead: record.isRead,
            readAt: record.readAt,
            attachmentName: record.attachmentName,
            attachmentType: record.attachmentType,
            attachmentSize: record.attachmentSize,
            attachmentExpires: record.attachmentExpires,
            attachmentURL: record.attachmentURL,
            attachmentLocalPath: record.attachmentLocalPath
        )
    }

    var snapshot: MessageSnapshot {
        MessageSnapshot(
            id: messageID,
            sequenceID: sequenceID,
            time: time,
            title: title,
            body: body,
            isMarkdown: isMarkdown,
            priority: priority,
            tags: tags,
            click: click,
            icon: icon,
            actions: actionsJSON.flatMap { try? JSONDecoder().decode([NtfyAction].self, from: $0) } ?? [],
            isRead: isRead,
            // An unread row's `readAt` is when it was marked unread (#34).
            readAt: isRead ? readAt : nil,
            attachment: attachmentURL.map { url in
                AttachmentSnapshot(
                    name: attachmentName ?? "attachment",
                    type: attachmentType,
                    size: attachmentSize,
                    expires: attachmentExpires,
                    url: url,
                    localPath: attachmentLocalPath
                )
            }
        )
    }
}
