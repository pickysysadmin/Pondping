//
//  Snapshots.swift
//  Pondping
//

import Foundation
import SwiftData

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
    /// A name from a link or an account and one the reader typed are the same
    /// column, so both are cleaned, on the way out: a row stored before #93 is
    /// covered too (#115).
    let customDisplayName: ForeignName?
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
    /// When the reader subscribed, by this device's clock.
    let createdAt: Date

    /// What the sidebar shows: the rename if there is one (ntfy-ios PR 50).
    var displayName: String { customDisplayName?.text ?? topic }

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
    /// The server's own time, when `time` was limited (#116).
    var originalTime: Date? = nil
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
    let name: ForeignName
    let type: String?
    let size: Int64?
    let expires: Date?
    let url: String
    /// Relative to the App Group container. Nil until #10 downloads it.
    let localPath: String?

    /// The name is cleaned here rather than when it's stored, because every
    /// view and notification reads it from a snapshot, so a row stored before
    /// #93 is covered too.
    init(name: String, type: String?, size: Int64?, expires: Date?, url: String, localPath: String?) {
        self.name = ForeignName(name, maxLength: ForeignName.maxFileNameLength) ?? "attachment"
        self.type = type
        self.size = size
        self.expires = expires
        self.url = url
        self.localPath = localPath
    }
}

/// One row of the download queue: what `AttachmentDownloader` needs to
/// decide and fetch, and nothing else (#82, F-b2f2aafcc4).
///
/// Not a `MessageSnapshot`, which carries a body of up to 32 KB and decodes
/// the actions for every row. Rows with an external link never download by
/// themselves (I14), so they stay in the queue for good, and a publisher can
/// fill a topic with them. The queue was every such row in every topic as a
/// full snapshot, on every sweep.
nonisolated struct PendingAttachment: Sendable, Hashable {
    let id: MessageID
    let time: Date
    let isRead: Bool
    let attachment: AttachmentSnapshot

    init(id: MessageID, time: Date, isRead: Bool, attachment: AttachmentSnapshot) {
        self.id = id
        self.time = time
        self.isRead = isRead
        self.attachment = attachment
    }

    /// For a tap, which starts from the message the detail shows.
    init?(_ message: MessageSnapshot) {
        guard let attachment = message.attachment else { return nil }
        self.init(id: message.id, time: message.time, isRead: message.isRead, attachment: attachment)
    }
}

/// One page of the download queue (#82). `fetched` counts the rows read,
/// expired ones included, so the next page starts after them.
nonisolated struct PendingAttachmentPage: Sendable {
    let items: [PendingAttachment]
    let fetched: Int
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

/// How far a Mark All as Read goes: each topic's newest message in the scope
/// when the reader asked (#83).
///
/// One cutoff per topic, not one for the scope. A server picks its messages'
/// `time`, so one future-dated message made the newest in All Topics or a
/// priority inbox a cutoff years ahead, and every other server's messages
/// that arrived after the list loaded were marked read unseen
/// (X-91994487c7). Per topic, a server's times decide only how far its own
/// topic is marked, as they already did for its own list (N7). Clamping the
/// cutoff to the device clock was the alternative, but it left a message
/// unread after Mark All whenever its server's clock ran a little ahead.
nonisolated struct ReadCutoffs: Sendable, Hashable {
    /// The newest message time in scope, by subscription. A subscription
    /// that isn't here is left alone.
    var bySubscription: [UUID: Date]
    /// A priority inbox's priority (#41): only its messages are marked, and a
    /// marker moves only as far as that priority's newest.
    var priority: Int?
    /// The last row the store had when these were read (#140). Rows after it
    /// are left alone whatever their time: ntfy's times are whole seconds,
    /// so a message sent in the same second as the newest one listed, or one
    /// that came late, is within the cutoff although the reader never saw it.
    ///
    /// A model id works for this because the store hands them out in order
    /// and never again, across the app and the extension. Nil is no limit,
    /// for tests that write their own cutoffs. The store always sets it.
    var newestRow: PersistentIdentifier?

    init(bySubscription: [UUID: Date] = [:], priority: Int? = nil, newestRow: PersistentIdentifier? = nil) {
        self.bySubscription = bySubscription
        self.priority = priority
        self.newestRow = newestRow
    }

    var isEmpty: Bool { bySubscription.isEmpty }

    /// Adds another topic's, for a server's mark (#62). The earlier row limit
    /// wins, so a message stored between the two reads stays unread.
    mutating func merge(_ other: ReadCutoffs) {
        bySubscription.merge(other.bySubscription) { $1 }
        newestRow = [newestRow, other.newestRow].compactMap(\.self).min()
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
    /// match that sorts late isn't cut before the search sees it. Never nil,
    /// so no query can load every message (#117).
    var limit: Int = RetentionRules.defaultMessagesPerTopic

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

/// What an upsert did.
nonisolated struct UpsertResult: Sendable, Equatable {
    /// The messages that weren't in the store before, updates included.
    var inserted: [MessageID] = []
    /// Downloaded files whose message now has another attachment, or none, for
    /// the caller to delete (#101). The row was the only thing that knew the
    /// path, so without this the file outlived the message, the topic and the
    /// server, and counted against the storage total, until the next launch.
    var supersededAttachmentPaths: [String] = []
}

/// One request waiting in an outbox for the server (`OutboxSender`): a
/// sequence in a topic, and which of that sequence's requests it is.
nonisolated struct OutboxItem: Sendable, Hashable {
    let subscriptionID: UUID
    let sequenceID: String
    let row: Row

    /// Tells a row from a later one for the same sequence (#123). A batch is
    /// sent over minutes, and meanwhile an update can cancel a row and the
    /// reader can queue another. By sequence alone, the old one was still sent,
    /// and finishing it finished the new one too, unsent.
    enum Row: Sendable, Hashable {
        /// The `PendingClear` itself: a cancelled one is deleted, and SQLite's
        /// Core Data store never gives its id to another.
        case clear(PersistentIdentifier)
        /// A tombstone is one row a sequence, written again by each delete.
        case delete(ntfyID: String, deletedAt: Date)
    }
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
        let originalTime: Date?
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
        /// Its sequence held other rows when it was deleted, so an undo puts
        /// it back beside them (#124).
        var sharedSequence = false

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
            customDisplayName: ForeignName(customDisplayName),
            sortOrder: sortOrder,
            lastReadMessageID: lastReadMessageID,
            lastReadAt: lastReadAt,
            retentionOverrideDays: retentionOverrideDays,
            isMuted: isMuted,
            newestMessageTime: newestMessageTime,
            createdAt: createdAt
        )
    }
}

nonisolated extension DeletedMessage {
    /// See `Message.orderTime`.
    var orderTime: Date { originalTime ?? messageTime }
}

nonisolated extension Message {

    /// Builds a row from a received message. Returns nil for anything that
    /// isn't a `message` event: control events aren't content, and deletes and
    /// clears act on other rows (#6).
    convenience init?(_ message: NtfyMessage, subscriptionID: UUID, latestTime: Date) {
        guard message.event == .message else { return nil }
        self.init(
            subscriptionID: subscriptionID, ntfyID: message.id, sequenceID: message.effectiveSequenceID,
            time: .distantPast
        )
        setTime(message.time, latest: latestTime)
        _ = apply(message, latestTime: latestTime)
    }

    /// The server's own time, limited or not. Which of two events in a
    /// sequence is newer, and whether a message is behind the sync marker, go
    /// by this: limited times depend on when each was delivered (#116).
    var orderTime: Date { originalTime ?? time }

    private func setTime(_ sent: Date, latest: Date) {
        time = min(sent, latest)
        originalTime = sent > latest ? sent : nil
    }

    /// Copies the server's fields onto the row, leaving the local ones (read
    /// state, the downloaded attachment) alone. Not `sequenceID`, which is set
    /// only when the row is made: a server that sent stored ids again under
    /// one sequence put thousands of rows in it (#124, F-4cf7161758). ntfy
    /// never sends an id again with another sequence: an update has a new id.
    ///
    /// ntfy messages are immutable, so on a re-delivery this rewrites the same
    /// values. It exists so the app and the extension can both write a message
    /// without coordinating who did first.
    ///
    /// Every field goes through `StoredMessageLimits` (#71), so a message
    /// keeps a bounded number of bytes whatever the server sends.
    ///
    /// The time only changes when the server's own time does. Limiting it
    /// again on a re-delivery would give a later one, and move the message up
    /// the list each time (#116).
    ///
    /// - Parameter latestTime: the most `time` may be.
    /// - Returns: the downloaded file the row no longer points to, if any
    ///   (#101).
    func apply(_ message: NtfyMessage, latestTime: Date) -> String? {
        let previousPath = attachmentLocalPath
        if message.time != orderTime { setTime(message.time, latest: latestTime) }
        title = message.title.map { StoredMessageLimits.truncated($0, maxBytes: StoredMessageLimits.titleBytes) }
        body = StoredMessageLimits.storedBody(Self.decodedBody(message))
        isMarkdown = message.isMarkdown
        priority = message.effectivePriority
        tags = StoredMessageLimits.storedTags(message.tags)
        click = StoredMessageLimits.storedURL(message.click)
        icon = StoredMessageLimits.storedURL(message.icon)
        actionsJSON = StoredMessageLimits.storedActions(message.actions)

        if let attachment = message.attachment, StoredMessageLimits.storedURL(attachment.url) != nil {
            if attachmentURL != attachment.url {
                // A different file. The old download no longer describes it.
                attachmentLocalPath = nil
            }
            attachmentName = StoredMessageLimits.truncated(attachment.name.text, maxBytes: StoredMessageLimits.nameBytes)
            attachmentType = attachment.type.flatMap { $0.utf8.count <= StoredMessageLimits.nameBytes ? $0 : nil }
            attachmentSize = attachment.size
            attachmentExpires = attachment.expires
            attachmentURL = attachment.url
        } else {
            // An update with no attachment, or none that can be stored, must
            // not show the replaced message's file as its own (#99,
            // F-f365bfed38).
            attachmentName = nil
            attachmentType = nil
            attachmentSize = nil
            attachmentExpires = nil
            attachmentURL = nil
            attachmentLocalPath = nil
        }
        return attachmentLocalPath == nil ? previousPath : nil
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

    /// Whether the message's ids can be stored (#71). ntfy's are 12 letters
    /// and digits; a server that sends one of 1 MiB would otherwise store it
    /// twice per row, past every field cap. Only the length is checked: the
    /// characters are made safe where an id goes into a path or a URL
    /// (`AttachmentFiles.relativePath`, `NtfyClient.clear` and `delete`).
    static func hasStorableIDs(_ message: NtfyMessage) -> Bool {
        [message.id, message.effectiveSequenceID].allSatisfy { !$0.isEmpty && $0.utf8.count <= StoredMessageLimits.idBytes }
    }

    /// Every column, for an undo of a delete (#42).
    var record: DeletedMessages.Record {
        DeletedMessages.Record(
            subscriptionID: subscriptionID,
            ntfyID: ntfyID,
            sequenceID: sequenceID,
            time: time,
            originalTime: originalTime,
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
            originalTime: record.originalTime,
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
            originalTime: originalTime,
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

// MARK: - Stored message limits

/// The most of each field a stored message keeps (#71, X-6b9b13fe65).
///
/// A stream or poll line can be 1 MiB (`NtfyClient.maxLineBytes`), and a
/// topic keeps 10,000 messages (#52), so a server with a raised
/// `message-size-limit`, or a compromised one, could make one topic about
/// 10 GB of the shared store. These caps bring the worst case to about 60 KB
/// a message, about 600 MB for a topic at the cap, while a stock server's
/// messages (4 KB bodies by default) never reach them.
///
/// Text is cut at a character boundary, and a cut body says so at its end.
/// A URL is dropped rather than cut, since half a link goes somewhere else.
nonisolated enum StoredMessageLimits {

    /// Eight times ntfy's default `message-size-limit` (4 KB). ntfy turns a
    /// longer body into an attachment when attachments are on, so this is
    /// reached only by a server that raised the limit.
    static let bodyBytes = 32_768
    /// A message id or sequence id. Longer ones aren't cut but dropped with
    /// their message, since the id is the row's identity.
    static let idBytes = 64
    static let titleBytes = 1_024
    static let maxTags = 20
    static let tagBytes = 128
    /// `click`, `icon` and the attachment's URL.
    static let urlBytes = 4_096
    /// More than ntfy's own limit of three, so nothing a server sends today
    /// is lost. Taken before anything is encoded, so a line of thousands of
    /// tiny actions costs a few encodes, not thousands.
    static let maxActions = 8
    /// The kept actions' URLs, headers and bodies together.
    static let actionsBytes = 16_384
    /// The attachment's name and MIME type.
    static let nameBytes = 256

    /// What ends a cut body, so the reader knows there was more.
    static let bodyCutNotice = "\n\n… (Pondping keeps the first \(bodyBytes / 1_024) KB of a message.)"

    static func storedBody(_ body: String) -> String {
        guard body.utf8.count > bodyBytes else { return body }
        return truncated(body, maxBytes: bodyBytes - bodyCutNotice.utf8.count) + bodyCutNotice
    }

    static func storedTags(_ tags: [String]) -> [String] {
        tags.prefix(maxTags).map { truncated($0, maxBytes: tagBytes) }
    }

    static func storedURL(_ url: String?) -> String? {
        guard let url, url.utf8.count <= urlBytes else { return nil }
        return url
    }

    /// The leading actions whose encoding fits, or nil for none.
    static func storedActions(_ actions: [NtfyAction]) -> Data? {
        let encoder = JSONEncoder()
        var kept = Array(actions.prefix(maxActions))
        while !kept.isEmpty {
            if let data = try? encoder.encode(kept), data.count <= actionsBytes { return data }
            kept.removeLast()
        }
        return nil
    }

    /// The longest prefix of whole characters that fits in `maxBytes` of
    /// UTF-8.
    static func truncated(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for index in text.indices {
            bytes += text[index].utf8.count
            if bytes > maxBytes { break }
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}
