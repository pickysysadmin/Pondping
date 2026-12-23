//
//  Models.swift
//  Pondping
//

import Foundation
import SwiftData

// Every model is `nonisolated`. The project builds with
// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which would otherwise pin these
// to the main actor and make them unreachable from the store actor that owns
// them, and from the Notification Service Extension (#12). See `SwiftDataStore`.
//
// Rows refer to each other by id columns (`serverID`, `subscriptionID`) rather
// than SwiftData relationships, as Pondscroll's `Article.feedID` does. A
// relationship would make every message fetch fault its subscription in, and
// the store's count and prune queries are simpler as flat predicates on an
// indexed column. Deleting a parent deletes its children explicitly, in
// `SwiftDataStore`. (#4)

// MARK: - Server

/// How a server authenticates. The secret itself is in the Keychain only
/// (`KeychainCredentialStore`, keyed by the normalised base URL, #3): this is
/// just enough for the UI to say "signed in as a user" or "uses a token"
/// without reading the Keychain.
nonisolated enum ServerAuthKind: String, Codable, Sendable, CaseIterable {
    case none
    case basic
    case token
}

/// A server the user has added.
@Model
nonisolated final class Server {
    #Unique<Server>([\.id], [\.baseURL])

    var id: UUID
    /// `NtfyServerURL.string`: normalised, the address the user typed. Also the
    /// Keychain account for this server's credentials.
    var baseURL: String
    /// The `base_url` the server reported in `/v1/config`, as written. Topic
    /// hashes use it in preference to `baseURL` (see `NtfyServer.hashBaseURL`),
    /// so it's kept rather than re-fetched before every relay registration. Nil
    /// until the config has been fetched, or when the server doesn't set one.
    /// Only a value with the same origin as `baseURL` is stored, and readers
    /// check that again (`NtfyServer.acceptedBaseURL`, #49).
    var reportedBaseURL: String?
    /// `ServerAuthKind`, stored raw so a row written by a newer build with a
    /// kind this one doesn't know still loads.
    var authKindRawValue: String
    /// Whether this server's topics register with the Pondping relay for
    /// instant push (#12). False for ntfy.sh, which only wakes the official app.
    var usesRelay: Bool
    var createdAt: Date

    var authKind: ServerAuthKind { ServerAuthKind(rawValue: authKindRawValue) ?? .none }

    init(
        id: UUID = UUID(),
        baseURL: String,
        reportedBaseURL: String? = nil,
        authKind: ServerAuthKind = .none,
        usesRelay: Bool = true,
        createdAt: Date = .now
    ) {
        self.id = id
        self.baseURL = baseURL
        self.reportedBaseURL = reportedBaseURL
        self.authKindRawValue = authKind.rawValue
        self.usesRelay = usesRelay
        self.createdAt = createdAt
    }
}

// MARK: - Subscription

/// One topic on one server.
@Model
nonisolated final class Subscription {
    #Unique<Subscription>([\.id], [\.serverID, \.topic])
    #Index<Subscription>([\.serverID])

    var id: UUID
    /// `Server.id`.
    var serverID: UUID
    var topic: String
    /// A local name that replaces the topic in the sidebar (ntfy-ios PR 50).
    /// Never sent anywhere.
    var customDisplayName: String?
    /// Position in the sidebar. Ascending.
    var sortOrder: Int
    /// The last-read marker (#8): the newest message the reader has reached in
    /// this topic, by opening it, seeing it in the list, or marking all read.
    /// It only moves forward. It's a position, not read state: a message
    /// marked unread again leaves it alone, and messages older than it can
    /// still be unread.
    var lastReadMessageID: String?
    /// The marker message's `time`, by the server's clock, **not** when the
    /// reader got there. The "New since you last read" divider compares
    /// against it, and it's kept here rather than looked up through the id so
    /// that a prune deleting the marker message can't lose the divider.
    /// #4 wrote it as the time of the mark-all; #8 changed its meaning before
    /// any release, rather than add a column and a V2 schema.
    var lastReadAt: Date?
    /// Days to keep read messages, overriding the app-wide setting. Nil follows
    /// the app-wide setting. #11 owns the setting and its UI.
    var retentionOverrideDays: Int?
    var isMuted: Bool
    /// The newest message this device has received for the topic, kept on the
    /// subscription rather than derived from `Message` rows, so that a prune
    /// can't lose it. `since=` polling resumes from here. If it were derived
    /// from the stored messages, a prune that emptied the topic would make the
    /// next poll start from scratch, and the server's cache would hand back the
    /// messages retention just removed. (#4)
    var newestMessageID: String?
    var newestMessageTime: Date?
    var createdAt: Date

    init(
        id: UUID = UUID(),
        serverID: UUID,
        topic: String,
        customDisplayName: String? = nil,
        sortOrder: Int = 0,
        lastReadMessageID: String? = nil,
        lastReadAt: Date? = nil,
        retentionOverrideDays: Int? = nil,
        isMuted: Bool = false,
        newestMessageID: String? = nil,
        newestMessageTime: Date? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.serverID = serverID
        self.topic = topic
        self.customDisplayName = customDisplayName
        self.sortOrder = sortOrder
        self.lastReadMessageID = lastReadMessageID
        self.lastReadAt = lastReadAt
        self.retentionOverrideDays = retentionOverrideDays
        self.isMuted = isMuted
        self.newestMessageID = newestMessageID
        self.newestMessageTime = newestMessageTime
        self.createdAt = createdAt
    }
}

// MARK: - Message

/// A received ntfy message.
///
/// Only `message` events are stored. Control events never are. A
/// `message_delete` removes the row and a `message_clear` marks it read, and
/// an update (a new id with this row's `sequenceID`) rewrites it in place
/// (#6).
@Model
nonisolated final class Message {
    /// ntfy ids are random per server, and two servers can mint the same one,
    /// so uniqueness is per subscription rather than global.
    #Unique<Message>([\.subscriptionID, \.ntfyID])
    /// `[priority]` serves a priority inbox and its count (#41). Not
    /// `[priority, isRead]`: every read-state change would then update one
    /// more index, and marking 7,500 read is already the slowest thing
    /// measured. An index isn't part of an entity's version hash (checked
    /// with Core Data's `entityVersionHashesByName`), so adding one needs no
    /// new `VersionedSchema`.
    #Index<Message>([\.subscriptionID], [\.isRead], [\.time], [\.subscriptionID, \.isRead], [\.priority])

    /// `Subscription.id`.
    var subscriptionID: UUID
    /// The server's message id.
    var ntfyID: String
    /// Groups a message with its later updates, deletes and clears (#3).
    /// Stored even when the server omitted it (it then equals `ntfyID`), so a
    /// lookup by sequence never has to special-case the first message.
    var sequenceID: String
    /// When the message was sent, by its server's clock, but never far in the
    /// future: a time past this device's clock plus
    /// `SwiftDataStore.futureAllowance` is limited as it's stored (#116). So
    /// the list, the cap, retention, read cutoffs and queues can use it as it
    /// is. To decide which of two events is newer, use `orderTime`.
    var time: Date
    /// The server's own time, when `time` had to be limited. Nil otherwise,
    /// and on every row from before V4 whose time was in the past (#116).
    var originalTime: Date?
    var title: String?
    var body: String
    var isMarkdown: Bool
    /// 1…5, with the server's default (3) filled in.
    var priority: Int
    var tags: [String]
    var click: String?
    var icon: String?
    /// `[NtfyAction]` as JSON in the server's own format. Opaque to the store,
    /// and decoded on the way out (`MessageSnapshot.actions`).
    var actionsJSON: Data?
    var isRead: Bool
    /// When the read state last changed by the reader's hand: when it was read,
    /// or, on an unread row, when it was marked unread (#34). That second
    /// meaning lets a replayed server clear lose to a later unread without a
    /// new column and a V3 schema. Nil on an unread row that was never read
    /// here, or that an update (#6) made new again. `MessageSnapshot.readAt`
    /// only shows the first meaning.
    var readAt: Date?

    // Attachment metadata, flattened. Nil `attachmentURL` means no attachment.
    var attachmentName: String?
    var attachmentType: String?
    var attachmentSize: Int64?
    /// When the server stops serving the file. #10 downloads it before then.
    var attachmentExpires: Date?
    var attachmentURL: String?
    /// The downloaded copy, relative to the App Group container so it survives
    /// the container moving between installs (#10).
    var attachmentLocalPath: String?

    init(
        subscriptionID: UUID,
        ntfyID: String,
        sequenceID: String? = nil,
        time: Date,
        originalTime: Date? = nil,
        title: String? = nil,
        body: String = "",
        isMarkdown: Bool = false,
        priority: Int = 3,
        tags: [String] = [],
        click: String? = nil,
        icon: String? = nil,
        actionsJSON: Data? = nil,
        isRead: Bool = false,
        readAt: Date? = nil,
        attachmentName: String? = nil,
        attachmentType: String? = nil,
        attachmentSize: Int64? = nil,
        attachmentExpires: Date? = nil,
        attachmentURL: String? = nil,
        attachmentLocalPath: String? = nil
    ) {
        self.subscriptionID = subscriptionID
        self.ntfyID = ntfyID
        self.sequenceID = sequenceID ?? ntfyID
        self.time = time
        self.originalTime = originalTime
        self.title = title
        self.body = body
        self.isMarkdown = isMarkdown
        self.priority = priority
        self.tags = tags
        self.click = click
        self.icon = icon
        self.actionsJSON = actionsJSON
        self.isRead = isRead
        self.readAt = readAt
        self.attachmentName = attachmentName
        self.attachmentType = attachmentType
        self.attachmentSize = attachmentSize
        self.attachmentExpires = attachmentExpires
        self.attachmentURL = attachmentURL
        self.attachmentLocalPath = attachmentLocalPath
    }
}

// MARK: - PendingClear

/// A read the server hasn't been told about yet (#28).
///
/// ntfy's `PUT /<topic>/<sequence_id>/clear` is how the web app and Pondping
/// on the reader's other devices learn that a message was read. The request
/// can't always go at once: the device is offline, or a mark-all is more
/// requests than the server's rate limit lets through in one go. So the read
/// is written here in the same save as the read state itself, and
/// `OutboxSender.readSync` works through the rows. A row in the store survives a
/// quit, which an in-memory queue wouldn't.
///
/// Keyed by sequence rather than message id, because that's what a clear
/// names, and an update (#6) keeps the sequence while changing the id.
@Model
nonisolated final class PendingClear {
    #Unique<PendingClear>([\.subscriptionID, \.sequenceID])

    /// `Subscription.id`. The server and topic are looked up when it's sent,
    /// so a server's change of address in between doesn't strand it.
    var subscriptionID: UUID
    var sequenceID: String
    /// The message's server time, so the newest reads go first: the ones
    /// still in the server's cache and on the reader's other screens.
    var messageTime: Date

    init(subscriptionID: UUID, sequenceID: String, messageTime: Date) {
        self.subscriptionID = subscriptionID
        self.sequenceID = sequenceID
        self.messageTime = messageTime
    }
}

// MARK: - DeletedMessage

/// A message the reader deleted (#42): a tombstone that keeps it from coming
/// back, and the outbox for telling the server, when the reader opted in.
///
/// **Why a tombstone, when `since=` resumes from `Subscription.newestMessageID`
/// and no delete moves that.** The extension's push fetch deliberately never
/// advances the marker (#4, #12), so a message that arrived by push sits
/// *after* it until the next catch-up. Deleted before then, the catch-up would
/// fetch it again. Retention and Delete All Read can remove such a message
/// too, so their deletes leave one as well.
///
/// **What it holds back:** a message in the sequence at or before
/// `orderTime`, by the server's clock. An update published later is new
/// content and comes through, as `SyncEngine.apply` already lets a message
/// republished after a server's `message_delete` stay (#6).
///
/// **When it goes:** once the marker is `lateArrivalAllowance` past
/// `orderTime`, `upsert` keeps the message out by itself and drops the
/// tombstone, unless it still has a server delete to send (#84, #99).
@Model
nonisolated final class DeletedMessage {
    #Unique<DeletedMessage>([\.subscriptionID, \.sequenceID])
    #Index<DeletedMessage>([\.subscriptionID], [\.awaitsServerDelete])

    /// `Subscription.id`.
    var subscriptionID: UUID
    var sequenceID: String
    /// The deleted row's id, which a relay-only notification names (#26).
    var ntfyID: String
    /// The deleted row's `Message.time`. Orders the server deletes.
    var messageTime: Date
    /// The deleted row's `Message.originalTime`. What's held back is decided
    /// by `orderTime`, or a message from the future, limited to a later time
    /// when it's delivered again, would get past its tombstone (#116).
    var originalTime: Date?
    /// When the reader deleted it, by this device's clock. The server delete
    /// waits out the undo window from here, so a quit during the window
    /// still sends it at the next launch, and an undo in time sends nothing.
    var deletedAt: Date
    /// A server delete is still to be sent (#42), because Sync Deletes with
    /// Server was on when the reader deleted it.
    var awaitsServerDelete: Bool

    init(
        subscriptionID: UUID,
        sequenceID: String,
        ntfyID: String,
        messageTime: Date,
        originalTime: Date? = nil,
        deletedAt: Date,
        awaitsServerDelete: Bool
    ) {
        self.subscriptionID = subscriptionID
        self.sequenceID = sequenceID
        self.ntfyID = ntfyID
        self.messageTime = messageTime
        self.originalTime = originalTime
        self.deletedAt = deletedAt
        self.awaitsServerDelete = awaitsServerDelete
    }
}

// MARK: - Schema

/// The first schema, named so the next one can be migrated *to* rather than
/// inferred at.
///
/// Copied from Pondscroll's reasoning: SwiftData's inferred migration copes with
/// an added optional attribute, but a new **non-optional** attribute fails the
/// store open outright ("Validation error missing attribute values on mandatory
/// destination attribute"). With the store shared with the Notification Service
/// Extension, a failed open costs pushes as well as the app. So a schema change
/// is a new `VersionedSchema` plus a stage in `PondpingMigrationPlan`.
nonisolated enum PondpingSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Server.self, Subscription.self, PondpingSchemaV3.Message.self]
    }
}

/// Adds `PendingClear`, the outbox for read sync (#28). Every V1 model is
/// unchanged, so the stage to it is lightweight.
nonisolated enum PondpingSchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Server.self, Subscription.self, PondpingSchemaV3.Message.self, PendingClear.self]
    }
}

/// Adds `DeletedMessage`, the tombstones and server-delete outbox (#42).
/// Again only a new entity, so the stage is lightweight.
///
/// `Message` and `DeletedMessage` here are copies, frozen as they were before
/// V4 gave each a column (#116). A version's hash comes from its classes, so
/// listing the live ones would change what V1 to V3 describe, and a store
/// they wrote wouldn't open. Never edit them: `FutureTimeTests` pins their
/// hashes. Before changing another live class, freeze it here the same way.
nonisolated enum PondpingSchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(3, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Server.self, Subscription.self, PondpingSchemaV3.Message.self, PendingClear.self, PondpingSchemaV3.DeletedMessage.self]
    }

    @Model
    nonisolated final class Message {
        #Unique<Message>([\.subscriptionID, \.ntfyID])
        #Index<Message>([\.subscriptionID], [\.isRead], [\.time], [\.subscriptionID, \.isRead], [\.priority])

        var subscriptionID: UUID
        var ntfyID: String
        var sequenceID: String
        var time: Date
        var title: String?
        var body: String
        var isMarkdown: Bool
        var priority: Int
        var tags: [String]
        var click: String?
        var icon: String?
        var actionsJSON: Data?
        var isRead: Bool
        var readAt: Date?

        var attachmentName: String?
        var attachmentType: String?
        var attachmentSize: Int64?
        var attachmentExpires: Date?
        var attachmentURL: String?
        var attachmentLocalPath: String?

        init(
            subscriptionID: UUID,
            ntfyID: String,
            sequenceID: String? = nil,
            time: Date,
            title: String? = nil,
            body: String = "",
            isMarkdown: Bool = false,
            priority: Int = 3,
            tags: [String] = [],
            click: String? = nil,
            icon: String? = nil,
            actionsJSON: Data? = nil,
            isRead: Bool = false,
            readAt: Date? = nil,
            attachmentName: String? = nil,
            attachmentType: String? = nil,
            attachmentSize: Int64? = nil,
            attachmentExpires: Date? = nil,
            attachmentURL: String? = nil,
            attachmentLocalPath: String? = nil
        ) {
            self.subscriptionID = subscriptionID
            self.ntfyID = ntfyID
            self.sequenceID = sequenceID ?? ntfyID
            self.time = time
            self.title = title
            self.body = body
            self.isMarkdown = isMarkdown
            self.priority = priority
            self.tags = tags
            self.click = click
            self.icon = icon
            self.actionsJSON = actionsJSON
            self.isRead = isRead
            self.readAt = readAt
            self.attachmentName = attachmentName
            self.attachmentType = attachmentType
            self.attachmentSize = attachmentSize
            self.attachmentExpires = attachmentExpires
            self.attachmentURL = attachmentURL
            self.attachmentLocalPath = attachmentLocalPath
        }
    }

    @Model
    nonisolated final class DeletedMessage {
        #Unique<DeletedMessage>([\.subscriptionID, \.sequenceID])
        #Index<DeletedMessage>([\.subscriptionID], [\.awaitsServerDelete])

        var subscriptionID: UUID
        var sequenceID: String
        var ntfyID: String
        var messageTime: Date
        var deletedAt: Date
        var awaitsServerDelete: Bool

        init(
            subscriptionID: UUID,
            sequenceID: String,
            ntfyID: String,
            messageTime: Date,
            deletedAt: Date,
            awaitsServerDelete: Bool
        ) {
            self.subscriptionID = subscriptionID
            self.sequenceID = sequenceID
            self.ntfyID = ntfyID
            self.messageTime = messageTime
            self.deletedAt = deletedAt
            self.awaitsServerDelete = awaitsServerDelete
        }
    }
}

/// Adds `originalTime` to `Message` and `DeletedMessage` (#116).
nonisolated enum PondpingSchemaV4: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(4, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Server.self, Subscription.self, Message.self, PendingClear.self, DeletedMessage.self]
    }

    /// Limits the times a store already holds, as `upsert` does for new ones.
    ///
    /// Here, and not in every prune, because it must run only once: on a
    /// device whose clock is reset to years ago, a repeated pass would take
    /// every message for one from the future and flatten the whole history.
    ///
    /// Rows keep their order, a millisecond apart, ending at the limit. In
    /// pages of light rows, because the extension may be the one to open the
    /// store first after an update, and it has little memory. The messages'
    /// pages are by hand, not `forEachPage`, because each new time depends on
    /// the order.
    static func limitStoredTimes(in context: ModelContext, now: Date, pageSize: Int = 500) throws {
        let limit = now.addingTimeInterval(SwiftDataStore.futureAllowance)

        let messages = #Predicate<Message> { $0.time > limit }
        var messagePage = FetchDescriptor(predicate: messages, sortBy: [SortDescriptor(\.time), SortDescriptor(\.ntfyID)])
        messagePage.fetchLimit = pageSize
        messagePage.propertiesToFetch = [\.time, \.originalTime]
        var left = try context.fetchCount(FetchDescriptor(predicate: messages))
        while left > 0 {
            let rows = try context.fetch(messagePage)
            guard !rows.isEmpty else { break }
            for row in rows {
                left -= 1
                row.originalTime = row.time
                row.time = limit.addingTimeInterval(-Double(max(left, 0)) / 1_000)
            }
            try context.save()
        }

        // Finished even if cancelled, because this never runs again.
        try context.forEachPage(
            matching: #Predicate<DeletedMessage> { $0.messageTime > limit },
            fetching: [\.messageTime, \.originalTime], size: pageSize, finishesIfCancelled: true
        ) { rows in
            for tombstone in rows {
                tombstone.originalTime = tombstone.messageTime
                tombstone.messageTime = limit
            }
        }
        try context.forEachPage(
            matching: #Predicate<PendingClear> { $0.messageTime > limit },
            fetching: [\.messageTime], size: pageSize, finishesIfCancelled: true
        ) { for clear in $0 { clear.messageTime = limit } }
        // fetch-rule: the topics the reader added
        for subscription in try context.fetch(FetchDescriptor<Subscription>()) {
            if let marker = subscription.newestMessageTime, marker > limit { subscription.newestMessageTime = limit }
            if let lastRead = subscription.lastReadAt, lastRead > limit { subscription.lastReadAt = limit }
        }
        try context.save()
    }
}

/// Adding a version means adding it to `schemas` *and* the stage that gets
/// rows there. See `PondpingSchemaV1`.
nonisolated enum PondpingMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [PondpingSchemaV1.self, PondpingSchemaV2.self, PondpingSchemaV3.self, PondpingSchemaV4.self]
    }

    static var stages: [MigrationStage] {
        [
            .lightweight(fromVersion: PondpingSchemaV1.self, toVersion: PondpingSchemaV2.self),
            .lightweight(fromVersion: PondpingSchemaV2.self, toVersion: PondpingSchemaV3.self),
            // `try?`: a throw here would fail the store's open, which costs
            // pushes as well as the app. A time left in the future only sorts
            // wrongly, because `tombstoneFloor` never trusts one.
            .custom(
                fromVersion: PondpingSchemaV3.self, toVersion: PondpingSchemaV4.self, willMigrate: nil,
                didMigrate: { try? PondpingSchemaV4.limitStoredTimes(in: $0, now: .now) }
            ),
        ]
    }
}

/// The one place a container is built, so the app, the extension and the tests
/// can't drift apart.
nonisolated enum PondpingSchema {

    static let appGroupIdentifier = "group.ca.pickysysadmin.Pondping"

    static var models: [any PersistentModel.Type] { PondpingSchemaV4.models }

    /// Where a container keeps its rows.
    nonisolated enum Location: Sendable, Equatable {
        /// The App Group container, shared with the Notification Service
        /// Extension (#12). The app and the extension must both use this.
        case appGroup
        /// A specific file. Tests use it to open two containers on one store,
        /// standing in for the app and the extension.
        case file(URL)
        case inMemory
    }

    static func container(_ location: Location) throws -> ModelContainer {
        let configuration: ModelConfiguration
        switch location {
        case .appGroup:
            // `groupContainer` resolves the App Group's directory itself and
            // fails the open if the entitlement is missing, rather than
            // quietly falling back to the app's own sandbox, which the
            // extension couldn't see.
            configuration = ModelConfiguration(
                "Pondping",
                groupContainer: .identifier(appGroupIdentifier),
                cloudKitDatabase: .none
            )
        case .file(let url):
            configuration = ModelConfiguration(url: url, cloudKitDatabase: .none)
        case .inMemory:
            configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        }
        return try ModelContainer(
            for: Schema(models),
            migrationPlan: PondpingMigrationPlan.self,
            configurations: configuration
        )
    }
}
