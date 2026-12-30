//
//  SwiftDataStore.swift
//  Pondping
//

import Foundation
import SwiftData

/// The SwiftData implementation of both store protocols (#4).
///
/// An actor, so every fetch and write happens off the main actor on a context
/// it owns. Callers get snapshots back, and no `ModelContext` or `@Model`
/// instance crosses this boundary.
///
/// Deliberately not `@ModelActor`, for the reason Pondscroll found (its #94):
/// that macro's `DefaultSerialModelExecutor` runs every job on the main thread,
/// wherever the actor is built. A plain actor runs on the cooperative pool.
/// `StoreThreadingTests` pins this.
///
/// The app and the Notification Service Extension (#12) each build one of these
/// over their own `ModelContainer` on the same App Group file. Every method
/// saves before it returns, so the other process sees a write as soon as the
/// call completes. Nothing here assumes this process is the only writer:
/// upserts dedupe against what's on disk, not against an in-memory cache.
actor SwiftDataStore: SubscriptionStore, MessageStore {

    nonisolated let modelContainer: ModelContainer

    /// Built on first use, inside the actor's isolation, not in `init` (#56).
    ///
    /// A synchronous actor `init` runs on its caller's thread, and
    /// `AppEnvironment` builds the store on the main actor (as do the tests). A
    /// context made there binds to the main queue, and its first use on the
    /// cooperative pool makes SwiftData log "Unbinding from the main queue".
    /// Created lazily, it's made on the thread that will use it. Ported from
    /// Pondscroll's fix for the same bug (its #122).
    private(set) lazy var modelContext: ModelContext = {
        contextWasCreatedOnMainThread = Thread.isMainThread
        let context = ModelContext(modelContainer)
        // Saves are explicit, so a write is visible to the other process at a
        // known point rather than whenever autosave runs.
        context.autosaveEnabled = false
        return context
    }()

    /// Where `modelContext` was built: nil until first use.
    /// `StoreThreadingTests` reads it.
    private(set) var contextWasCreatedOnMainThread: Bool?

    /// The clock `upsert` limits future times by (#116). Tests fix it,
    /// so a fixture's times stay in the past whatever the date.
    nonisolated let now: @Sendable () -> Date

    /// The most tombstones a topic keeps that have no server delete to send
    /// (#84). The same as the message cap: a reader's own deletes never come
    /// near it, and a server that holds the marker still (one repeated
    /// `time`) can't grow the table past it through retention or Delete All
    /// Read. Tests lower it.
    nonisolated let tombstonesPerTopic: Int

    /// The most rows a page of the store's own work holds (#83, #117). Tests
    /// lower it.
    nonisolated let pageSize: Int

    /// How far behind the sync marker a message may be and still be stored as
    /// new (#99, F-46ee4dd2d3). ntfy stamps a scheduled message with the time
    /// it was due and sends it on a timer, 10 s by default, so it can arrive
    /// behind newer messages: 3 s behind on 2.38.3. No `since=` poll returns
    /// it afterwards, so refusing it lost it for good. A minute covers a slow
    /// timer. Tombstones cover the same minute (`tombstoneFloor`), so what was
    /// removed in it still stays out.
    static let lateArrivalAllowance: TimeInterval = 60

    /// How far past this device's clock a message's time may be before it's
    /// limited (#116). The server picks the time, and one far ahead used to
    /// hold the top of the list and switch off what the sync marker decides.
    ///
    /// 30 s, because clocks set over the network agree to well within a
    /// second, so an honest server's times are kept exactly. It has to stay
    /// under `lateArrivalAllowance`: the marker takes a limited time too, so
    /// after one, whatever the server sends next with its clock put right is
    /// up to this far behind the marker and must still be stored. The other
    /// 30 s covers ntfy's timer for scheduled messages (10 s by default).
    nonisolated static let futureAllowance: TimeInterval = 30

    /// The most rows any page of the last Mark All as Read held, so a test
    /// fails if the pages go (#83).
    private(set) var largestMarkReadPage = 0
    /// The same for the last prune's aged-out attachments (#105).
    private(set) var largestPrunePage = 0
    /// The same for the last lookup of rows by sequence, however many shared
    /// one (#124, F-4cf7161758).
    private(set) var largestSequencePage = 0
    /// The most rows one batch of the last `readStates` held (#124,
    /// X-013681d439).
    private(set) var largestReadStateBatch = 0
    /// Chunks the last search fetched (#124, F-4565774dd9).
    private(set) var searchChunksRun = 0
    /// Called after each chunk of a search, so a test can act in the middle of
    /// one. Nil outside tests.
    private var searchChunkRan: (@Sendable (Int) -> Void)?

    /// The most read clears a topic keeps queued (#105): one for each message
    /// it can hold. Tests lower it.
    nonisolated let clearsPerTopic: Int

    /// Told what this store forgets, so a message it no longer knows was read
    /// or alerted can't pass for new (#119). No default, so a caller can't
    /// leave it out by accident. Nil in most tests.
    nonisolated let alerted: AlertedMessages?

    init(
        modelContainer: ModelContainer,
        alerted: AlertedMessages?,
        now: @escaping @Sendable () -> Date = { .now },
        tombstonesPerTopic: Int = RetentionRules.defaultMessagesPerTopic,
        pageSize: Int = ModelContext.defaultPageSize,
        clearsPerTopic: Int = RetentionRules.defaultMessagesPerTopic
    ) {
        self.clearsPerTopic = clearsPerTopic
        self.alerted = alerted
        self.modelContainer = modelContainer
        self.now = now
        self.tombstonesPerTopic = tombstonesPerTopic
        self.pageSize = max(pageSize, 1)
    }

    /// What a tombstone needs from a deleted row (#84). The bulk deletes read
    /// only these columns, not whole rows: a flood can put thousands of
    /// rows past the marker, and the extension has about 24 MB to spare.
    fileprivate nonisolated struct TombstoneKey: Sendable {
        let subscriptionID: UUID
        let sequenceID: String
        let ntfyID: String
        let time: Date
        let originalTime: Date?

        var orderTime: Date { originalTime ?? time }
    }

    /// The ceiling on ids in one `contains` predicate. One very wide predicate
    /// is slower than several narrow ones, and some SQLite builds refuse it.
    private static let fetchBatchSize = 500

    // MARK: - Servers

    func servers() throws -> [ServerSnapshot] {
        // fetch-rule: the servers the reader added
        try modelContext.fetch(FetchDescriptor<Server>(sortBy: [SortDescriptor(\.createdAt)]))
            .map(\.snapshot)
    }

    func server(id: UUID) throws -> ServerSnapshot? {
        try fetchServer(id)?.snapshot
    }

    func addServer(
        _ baseURL: NtfyServerURL,
        authKind: ServerAuthKind,
        usesRelay: Bool
    ) throws -> ServerSnapshot {
        let address = baseURL.string
        var descriptor = FetchDescriptor<Server>(predicate: #Predicate { $0.baseURL == address })
        descriptor.fetchLimit = 1
        if let existing = try modelContext.fetch(descriptor).first {
            return existing.snapshot
        }
        let server = Server(baseURL: address, authKind: authKind, usesRelay: usesRelay)
        modelContext.insert(server)
        try modelContext.save()
        return server.snapshot
    }

    func setReportedBaseURL(_ reportedBaseURL: String?, serverID: UUID) throws {
        guard let server = try fetchServer(serverID) else { throw PersistenceError.serverNotFound(serverID) }
        server.reportedBaseURL = reportedBaseURL
        try modelContext.save()
    }

    func setAuthKind(_ authKind: ServerAuthKind, serverID: UUID) throws {
        guard let server = try fetchServer(serverID) else { throw PersistenceError.serverNotFound(serverID) }
        server.authKindRawValue = authKind.rawValue
        try modelContext.save()
    }

    @discardableResult
    func deleteServer(id: UUID) throws -> RemovalResult {
        let serverID = id
        let subscriptions = try modelContext.fetch(
            // fetch-rule: the topics the reader added
            FetchDescriptor<Subscription>(predicate: #Predicate { $0.serverID == serverID })
        )
        var result = RemovalResult()
        for subscription in subscriptions {
            try recordRemoval(of: subscription)
            result.merge(try deleteMessages(subscriptionID: subscription.id, leaves: .nothing))
            try deletePendingClears(subscriptionID: subscription.id)
            try deleteTombstones(subscriptionID: subscription.id)
            modelContext.delete(subscription)
        }
        try modelContext.delete(model: Server.self, where: #Predicate { $0.id == serverID })
        try modelContext.save()
        return result
    }

    // MARK: - Subscriptions

    func subscriptions() throws -> [SubscriptionSnapshot] {
        try fetchSubscriptions().map(\.snapshot)
    }

    func subscription(id: UUID) throws -> SubscriptionSnapshot? {
        try fetchSubscription(id)?.snapshot
    }

    /// On a context of its own, as a precaution: `modelContext` may still hold
    /// a row with the values it had before the other process saved.
    func currentSubscriptions() throws -> [SubscriptionSnapshot] {
        // fetch-rule: the topics the reader added
        try ModelContext(modelContainer).fetch(FetchDescriptor<Subscription>(
            sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)]
        )).map(\.snapshot)
    }

    func addSubscription(topic: String, serverID: UUID, displayName: String?) throws -> SubscriptionSnapshot {
        guard NtfyTopic.isValid(topic) else { throw PersistenceError.invalidTopic(topic) }
        guard try fetchServer(serverID) != nil else { throw PersistenceError.serverNotFound(serverID) }

        var descriptor = FetchDescriptor<Subscription>(
            predicate: #Predicate { $0.serverID == serverID && $0.topic == topic }
        )
        descriptor.fetchLimit = 1
        if let existing = try modelContext.fetch(descriptor).first {
            return existing.snapshot
        }

        let nextOrder = (try fetchSubscriptions().last?.sortOrder ?? -1) + 1
        let subscription = Subscription(serverID: serverID, topic: topic, sortOrder: nextOrder)
        subscription.customDisplayName = Self.storedName(displayName)
        modelContext.insert(subscription)
        try modelContext.save()
        return subscription.snapshot
    }

    @discardableResult
    func deleteSubscription(id: UUID) throws -> RemovalResult {
        if let subscription = try fetchSubscription(id) { try recordRemoval(of: subscription) }
        let result = try deleteMessages(subscriptionID: id, leaves: .nothing)
        try deletePendingClears(subscriptionID: id)
        try deleteTombstones(subscriptionID: id)
        let subscriptionID = id
        try modelContext.delete(model: Subscription.self, where: #Predicate { $0.id == subscriptionID })
        try modelContext.save()
        return result
    }

    func rename(subscriptionID: UUID, to name: String?) throws {
        let subscription = try requireSubscription(subscriptionID)
        subscription.customDisplayName = Self.storedName(name)
        try modelContext.save()
    }

    /// A local name as it's kept: trimmed, and nil when that leaves nothing.
    private static func storedName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    func setMuted(_ isMuted: Bool, subscriptionID: UUID) throws {
        try requireSubscription(subscriptionID).isMuted = isMuted
        try modelContext.save()
    }

    func setRetentionOverride(_ retention: MessageRetention?, subscriptionID: UUID) throws {
        // Stored as the day count, with -1 for Never, in #4's column (#11).
        try requireSubscription(subscriptionID).retentionOverrideDays = retention?.rawValue
        try modelContext.save()
    }

    func reorderSubscriptions(_ ids: [UUID]) throws {
        let all = try fetchSubscriptions()
        let named = ids.compactMap { id in all.first { $0.id == id } }
        let rest = all.filter { !ids.contains($0.id) }
        for (index, subscription) in (named + rest).enumerated() {
            subscription.sortOrder = index
        }
        try modelContext.save()
    }

    // MARK: - Messages

    @discardableResult
    func upsert(
        _ messages: [NtfyMessage],
        subscriptionID: UUID,
        advancesSyncMarker: Bool
    ) throws -> UpsertResult {
        let subscription = try requireSubscription(subscriptionID)
        // An id that isn't ntfy's shape is dropped, not cut: it's the row's
        // identity (#71).
        let incoming = messages.filter { $0.event == .message && Message.hasStorableIDs($0) }
        guard !incoming.isEmpty else { return UpsertResult() }

        var known = try fetchMessages(withNtfyIDs: incoming.map(\.id), subscriptionID: subscriptionID)
        let sequenceIDs = incoming.map(\.effectiveSequenceID)
        let tombstones = try fetchTombstones(sequenceIDs: sequenceIDs, subscriptionID: subscriptionID)
        // Fetched once and kept current below. A fetch per message, with no
        // index on `sequenceID`, let one hostile poll hold the store for a
        // time that grew with messages times rows (#99, F-ef17750bfb).
        var current = try fetchNewestRows(sequenceIDs: sequenceIDs, subscriptionID: subscriptionID)
        // Sequences that got new content, whose queued clears are dropped in
        // one go at the end.
        var updated: Set<String> = []
        var result = UpsertResult()
        let markerBefore = subscription.newestMessageTime
        // Behind the marker means removed (#84).
        let floor = markerBefore.map(tombstoneFloor)
        // The newest limited time so far, to keep limited messages in order.
        var newestLimited = markerBefore

        for message in incoming {
            let sequenceID = message.effectiveSequenceID
            // The one place a future time is limited (#116). Just past the
            // marker if that's later than the clock allows: on a device whose
            // clock is slow, every honest message is from the future, and
            // each still goes on top of the last instead of below everything
            // stored before the clock went wrong. A millisecond apart, so a
            // whole poll of them keeps the server's order.
            let latestTime = max(
                now().addingTimeInterval(Self.futureAllowance),
                newestLimited?.addingTimeInterval(0.001) ?? .distantPast
            )
            if message.time > latestTime { newestLimited = latestTime }
            // The time the message is stored with, or was when it's held back,
            // for the marker: a re-delivery mustn't move that on either.
            let storedTime: Date
            if known[message.id] == nil,
               let tombstone = tombstones[sequenceID],
               message.time <= tombstone.orderTime {
                // The reader deleted it (#42): a catch-up from a marker a push
                // never moved, or the extension fetching it late. It still
                // moves the marker below, which is what lets the tombstone go.
                storedTime = min(message.time, tombstone.messageTime)
            } else if let row = known[message.id] {
                // It stays in the sequence it was stored in, whatever this
                // copy says (#124, F-4cf7161758).
                if let path = row.apply(message, latestTime: latestTime) { result.supersededAttachmentPaths.append(path) }
                if current[row.sequenceID] == nil { current[row.sequenceID] = row }
                storedTime = row.time
            } else if let row = current[sequenceID], Self.isSuperseded(message, by: row) {
                // Older than what its sequence already holds (#99): a push
                // the relay replayed or APNs delivered late (F-7f8685f44c),
                // the stream resuming from its own cursor, or a catch-up that
                // returns the original after a push stored its update
                // (X-e0161a2d87). Storing it would roll the message back, or
                // add a second row. It still moves the marker below.
                storedTime = min(message.time, row.time)
            } else if let row = current[sequenceID] {
                // An update (#6): a new id carrying an earlier message's
                // `sequence_id`. ntfy publishes one to replace a notification in
                // place, so the row is rewritten rather than a second row
                // added. It's new content, so it's unread again, and it counts
                // as new for the extension, which should show it.
                known.removeValue(forKey: row.ntfyID)
                // Sent in the same second, it may be the older one, replayed
                // (`isSuperseded` can't tell). The reader has read what came
                // after it, so it isn't critical (#119).
                if row.isRead, message.time == row.orderTime {
                    let sent = AlertedMessages.Sent(time: row.time, originalTime: row.originalTime)
                    _ = try recordForgotten(sent, subscriptionID: subscriptionID)
                }
                row.ntfyID = message.id
                if let path = row.apply(message, latestTime: latestTime) { result.supersededAttachmentPaths.append(path) }
                storedTime = row.time
                row.isRead = false
                row.readAt = nil
                // A clear queued for the old content would name this
                // sequence, and so clear the new content, unread, everywhere
                // (#28).
                updated.insert(sequenceID)
                known[message.id] = row
                result.inserted.append(row.messageID)
            } else if let floor, message.time < floor {
                // Not stored, and well behind the marker (#84). Everything up
                // to there was stored when the marker moved, so this one was
                // removed since: deleted by the reader after its tombstone
                // expired, pruned, trimmed by the cap, or deleted by the
                // server. The stream's own resume cursor, the extension's
                // fetch by id and a poll that falls back to the whole cache
                // can all return it (X-614c0b6824, X-c4b55f3bb4). This is
                // what makes expiring tombstones by the marker safe. Not
                // right up to the marker: see `lateArrivalAllowance`.
                storedTime = message.time
            } else if let row = Message(message, subscriptionID: subscriptionID, latestTime: latestTime) {
                modelContext.insert(row)
                storedTime = row.time
                // Registered at once, so a batch that repeats an id updates the
                // row it just inserted instead of inserting it twice.
                known[message.id] = row
                current[sequenceID] = row
                // New content in a sequence the reader deleted. A server
                // delete still queued names the whole sequence, so sending it
                // would delete this too, for every subscriber (#99,
                // X-472e587e9f).
                tombstones[sequenceID]?.awaitsServerDelete = false
                // The same for a clear queued before the old row went.
                if sequenceID != message.id { updated.insert(sequenceID) }
                result.inserted.append(row.messageID)
            } else {
                continue
            }

            // In arrival order, so among messages in the same second the last
            // one the server sent wins, which is the one `since=` must name.
            if advancesSyncMarker,
               subscription.newestMessageTime.map({ storedTime >= $0 }) ?? true {
                subscription.newestMessageID = message.id
                subscription.newestMessageTime = storedTime
            }
        }

        for clear in try fetchPendingClears(sequenceIDs: Array(updated), subscriptionID: subscriptionID) {
            modelContext.delete(clear)
        }
        if let marker = subscription.newestMessageTime, marker != markerBefore {
            try dropPassedTombstones(subscriptionID: subscriptionID, marker: marker)
        }
        try modelContext.save()
        return result
    }

    /// A search lets other store work in between chunks, and stops when its
    /// task is cancelled (#124, F-4565774dd9). Without one it never suspends.
    ///
    /// So the store can change during a search. Each chunk starts after the
    /// last row of the one before, by `(time, model id)`, not at an offset:
    /// with an offset, a message stored or deleted in between shifted the
    /// rows, and the search showed one twice or missed one. A row whose time
    /// moves forward in between (an update) may be missed, and one deleted in
    /// between may still be in the results. Both changes reload the list.
    func messages(matching query: MessageQuery) async throws -> [MessageSnapshot] {
        let predicate = messagePredicate(
            query.scope,
            unreadOnly: query.unreadOnly,
            excluding: query.includesMutedTopics ? [] : try mutedSubscriptionIDs()
        )
        var descriptor = FetchDescriptor<Message>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.time, order: .reverse)]
        )
        guard let search = query.normalizedSearchText else {
            descriptor.fetchLimit = query.limit
            return try modelContext.fetch(descriptor).map(\.snapshot)
        }
        // In memory, after the fetch (#7). `title` is optional, and
        // `localizedStandardContains` through an optional in a `#Predicate`
        // is the kind of expression SwiftData has failed to translate at run
        // time rather than at compile time. Pondscroll searches the same way.
        //
        // In chunks, stopping once there are `limit` matches (#52). A topic
        // is capped at `RetentionRules.defaultMessagesPerTopic`, but All
        // Topics isn't, and one fetch of everything put every row in scope
        // in memory before the filter ran. By hand, not `forEachPage`: it
        // needs the newest first, to stop early. The model id breaks ties in
        // time: two topics may share an ntfy id (#117).
        descriptor.sortBy.append(SortDescriptor(\.persistentModelID))
        descriptor.fetchLimit = Self.searchChunkSize
        let aliases = EmojiTags.aliases(drawnAs: search)
        var matches: [MessageSnapshot] = []
        // A row already matched that an update has moved further down.
        var seen: Set<PersistentIdentifier> = []
        searchChunksRun = 0
        // Its own count: another search can run between chunks.
        var chunks = 0
        while true {
            try Task.checkCancellation()
            // In a function of its own, so a chunk's rows are released before
            // the search suspends: several can be waiting at once.
            let next = try searchChunk(descriptor, for: search, or: aliases, limit: query.limit, seen: &seen, into: &matches)
            chunks += 1
            searchChunksRun = chunks
            searchChunkRan?(chunks)
            guard let next, matches.count < query.limit else { return matches }
            let time = next.time, id = next.id
            descriptor.predicate = #Predicate<Message> { message in
                predicate.evaluate(message)
                    && (message.time < time || (message.time == time && message.persistentModelID > id))
            }
            await Task.yield()
        }
    }

    /// Adds one chunk's matches, and returns where the next one starts, or nil
    /// if this was the last.
    private func searchChunk(
        // fetch-rule: the caller set fetchLimit to searchChunkSize
        _ descriptor: FetchDescriptor<Message>,
        for search: String,
        or aliases: Set<String>,
        limit: Int,
        seen: inout Set<PersistentIdentifier>,
        into matches: inout [MessageSnapshot]
    ) throws -> (time: Date, id: PersistentIdentifier)? {
        let chunk = try modelContext.fetch(descriptor)
        for message in chunk
        where message.body.localizedStandardContains(search)
            || (message.title?.localizedStandardContains(search) ?? false)
            // As the publisher sent them, so `warning` finds a message that
            // shows ⚠️, and by the emoji itself (#146).
            || message.tags.contains(where: { $0.localizedStandardContains(search) || aliases.contains($0.lowercased()) }) {
            guard seen.insert(message.persistentModelID).inserted else { continue }
            matches.append(message.snapshot)
            if matches.count >= limit { return nil }
        }
        guard chunk.count == Self.searchChunkSize, let last = chunk.last else { return nil }
        return (last.time, last.persistentModelID)
    }

    func observeSearchChunks(_ observer: (@Sendable (Int) -> Void)?) {
        searchChunkRan = observer
    }

    /// Rows a search fetches at a time (#52).
    static let searchChunkSize = 1_000

    func message(id: MessageID) throws -> MessageSnapshot? {
        try fetchMessages(withNtfyIDs: [id.ntfyID], subscriptionID: id.subscriptionID)[id.ntfyID]?.snapshot
    }

    func currentMessage(id: MessageID) throws -> MessageSnapshot? {
        let subscriptionID = id.subscriptionID
        let ntfyID = id.ntfyID
        var descriptor = FetchDescriptor<Message>(
            predicate: #Predicate { $0.subscriptionID == subscriptionID && $0.ntfyID == ntfyID }
        )
        descriptor.fetchLimit = 1
        return try ModelContext(modelContainer).fetch(descriptor).first?.snapshot
    }

    func unreadCounts() throws -> UnreadCounts {
        // One count per subscription rather than one fetch of every unread row,
        // as Pondscroll's #89 found: this runs after every open, toggle and
        // sync, and a fetch grows with the unread backlog.
        var bySubscription: [UUID: Int] = [:]
        for subscription in try fetchSubscriptions() {
            let id = subscription.id
            let count = try modelContext.fetchCount(FetchDescriptor<Message>(
                predicate: #Predicate { $0.subscriptionID == id && !$0.isRead }
            ))
            if count > 0 { bySubscription[id] = count }
        }
        let total = try modelContext.fetchCount(
            FetchDescriptor<Message>(predicate: #Predicate { !$0.isRead })
        )
        return UnreadCounts(bySubscription: bySubscription, total: total)
    }

    func unreadCount(priority: Int, includingMuted: Bool) throws -> Int {
        try modelContext.fetchCount(FetchDescriptor<Message>(predicate: messagePredicate(
            .priority(priority),
            unreadOnly: true,
            excluding: includingMuted ? [] : try mutedSubscriptionIDs()
        )))
    }

    func setRead(_ ids: [MessageID], _ isRead: Bool) throws {
        let now = Date.now
        var changed: [Message] = []
        for (subscriptionID, group) in Dictionary(grouping: ids, by: \.subscriptionID) {
            let rows = try fetchMessages(withNtfyIDs: group.map(\.ntfyID), subscriptionID: subscriptionID)
            // Only on a real transition, so marking a read message read again
            // doesn't move when it was first read, or queue a second clear.
            for row in rows.values where row.isRead != isRead {
                row.isRead = isRead
                // On an unread row it's when the reader marked it unread, which
                // `markRead(sequenceIDs:)` weighs a server clear against (#34).
                row.readAt = now
                changed.append(row)
            }
        }
        if isRead {
            try enqueueClears(for: changed)
        } else {
            try dropClears(for: changed)
        }
        try modelContext.save()
    }

    /// Every delivered notification is asked about at once, so only two
    /// columns are read, and each batch is reduced to them before the next
    /// (#124, X-013681d439). Whole rows took about 60 KB each.
    func readStates(of ids: Set<MessageID>) throws -> [MessageID: Bool] {
        var states: [MessageID: Bool] = [:]
        largestReadStateBatch = 0
        for (subscriptionID, group) in Dictionary(grouping: ids, by: \.subscriptionID) {
            let named = group.map(\.ntfyID)
            for start in stride(from: 0, to: named.count, by: Self.fetchBatchSize) {
                let batch = Array(named[start..<min(start + Self.fetchBatchSize, named.count)])
                let rows = try modelContext.fetch(Self.readStateDescriptor(batch, subscriptionID: subscriptionID))
                largestReadStateBatch = max(largestReadStateBatch, rows.count)
                for row in rows {
                    states[MessageID(subscriptionID: subscriptionID, ntfyID: row.ntfyID)] = row.isRead
                }
            }
        }
        return states
    }

    /// Internal so a test can see which columns it asks for.
    nonisolated static func readStateDescriptor(_ ntfyIDs: [String], subscriptionID: UUID) -> FetchDescriptor<Message> {
        // fetch-rule: at most one row for each id given, unique by topic and ntfy id; readStates gives fetchBatchSize
        var descriptor = FetchDescriptor<Message>(predicate: #Predicate {
            $0.subscriptionID == subscriptionID && ntfyIDs.contains($0.ntfyID)
        })
        descriptor.propertiesToFetch = [\.ntfyID, \.isRead]
        return descriptor
    }

    func readCutoffs(in scope: MessageScope, includingMuted: Bool) throws -> ReadCutoffs {
        let priority: Int? = if case .priority(let priority) = scope { priority } else { nil }
        let ids: [UUID] = switch scope {
        case .subscription(let id): [id]
        case .all, .priority: try fetchSubscriptions().map(\.id)
        }
        let muted = includingMuted ? [] : Set(try mutedSubscriptionIDs())
        // Before the times (#140): the extension can store a message between
        // these fetches, and it then stays unread.
        var last = FetchDescriptor<Message>(sortBy: [SortDescriptor(\.persistentModelID, order: .reverse)])
        last.fetchLimit = 1
        last.propertiesToFetch = [\.time]
        // Nil would mean no limit, so an empty store has no cutoffs at all.
        guard let newestRow = try modelContext.fetch(last).first?.persistentModelID else {
            return ReadCutoffs(priority: priority)
        }
        var cutoffs = ReadCutoffs(priority: priority, newestRow: newestRow)
        for id in ids where !muted.contains(id) {
            cutoffs.bySubscription[id] = try newestTime(subscriptionID: id, priority: priority)
        }
        return cutoffs
    }

    func markAllRead(through cutoffs: ReadCutoffs) throws {
        let now = Date.now
        let anyPriority = cutoffs.priority == nil
        let priority = cutoffs.priority ?? 0
        largestMarkReadPage = 0
        for (id, cutoff) in cutoffs.bySubscription {
            let unread = Self.stored(upTo: cutoffs.newestRow, #Predicate<Message> { message in
                message.subscriptionID == id && !message.isRead && message.time <= cutoff
                    && (anyPriority || message.priority == priority)
            })
            // The fields a clear needs, not the body (up to 32 KB) or the
            // rest (#83). Finished even if cancelled: the reader asked for
            // it, and the marker below goes with it.
            let largest = try modelContext.forEachPage(
                matching: unread,
                fetching: [\.subscriptionID, \.sequenceID, \.time, \.isRead, \.readAt],
                size: pageSize,
                finishesIfCancelled: true
            ) { rows in
                for row in rows {
                    row.isRead = true
                    row.readAt = now
                }
                // In the same save as the read state, so a read is never
                // stored without its clear.
                try enqueueClears(for: rows)
            }
            guard largest > 0 else { continue }
            largestMarkReadPage = max(largestMarkReadPage, largest)

            // The marker goes to the newest message the reader saw, read or
            // not, so a message they'd already opened individually still
            // counts as where they got to. In a priority inbox, only as far
            // as that priority's newest (see the protocol).
            if let subscription = try fetchSubscription(id),
               let marker = try newestMessage(
                   subscriptionID: id, priority: cutoffs.priority, through: cutoff, storedUpTo: cutoffs.newestRow
               ) {
                subscription.advanceLastRead(to: marker)
            }
        }
        try modelContext.save()
    }

    /// `predicate`, less the rows stored after `row` (#140). A predicate of
    /// its own rather than an optional inside each, so that no limit adds
    /// nothing to the query.
    private static func stored(
        upTo row: PersistentIdentifier?, _ predicate: Predicate<Message>
    ) -> Predicate<Message> {
        guard let row else { return predicate }
        return #Predicate<Message> { predicate.evaluate($0) && $0.persistentModelID <= row }
    }

    /// The topic's newest message no later than `cutoff`, at one priority if
    /// given, and stored no later than `row` if given.
    private func newestMessage(
        subscriptionID id: UUID, priority: Int?, through cutoff: Date, storedUpTo row: PersistentIdentifier?
    ) throws -> Message? {
        var descriptor = newestDescriptor(subscriptionID: id, priority: priority, through: cutoff)
        descriptor.predicate = descriptor.predicate.map { Self.stored(upTo: row, $0) }
        return try modelContext.fetch(descriptor).first
    }

    /// Only the time: a list load reads one for every topic in All Topics
    /// or an inbox (#83).
    private func newestTime(subscriptionID id: UUID, priority: Int?) throws -> Date? {
        var descriptor = newestDescriptor(subscriptionID: id, priority: priority, through: nil)
        descriptor.propertiesToFetch = [\.time]
        return try modelContext.fetch(descriptor).first?.time
    }

    private func newestDescriptor(subscriptionID id: UUID, priority: Int?, through cutoff: Date?) -> FetchDescriptor<Message> {
        let anyPriority = priority == nil
        let priority = priority ?? 0
        let until = cutoff ?? .distantFuture
        var newest = FetchDescriptor<Message>(
            predicate: #Predicate { message in
                message.subscriptionID == id && message.time <= until
                    && (anyPriority || message.priority == priority)
            },
            sortBy: [SortDescriptor(\.time, order: .reverse)]
        )
        newest.fetchLimit = 1
        return newest
    }

    func lastReadMarker(for subscriptionID: UUID) throws -> LastReadMarker? {
        guard let subscription = try fetchSubscription(subscriptionID),
              let id = subscription.lastReadMessageID,
              let time = subscription.lastReadAt
        else { return nil }
        return LastReadMarker(messageID: id, time: time)
    }

    func advanceLastRead(to ids: [MessageID]) throws {
        var changed = false
        for (subscriptionID, group) in Dictionary(grouping: ids, by: \.subscriptionID) {
            guard let subscription = try fetchSubscription(subscriptionID) else { continue }
            let rows = try fetchMessages(withNtfyIDs: group.map(\.ntfyID), subscriptionID: subscriptionID)
            if let newest = rows.values.max(by: { $0.time < $1.time }),
               subscription.advanceLastRead(to: newest) {
                changed = true
            }
        }
        // No save when nothing moved: the list calls this on every scroll that
        // settles, and most of them don't move it.
        if changed { try modelContext.save() }
    }

    /// In pages, because a store from before #124 can hold thousands of rows
    /// in one sequence (F-4cf7161758). Each page is saved with its tombstones.
    /// If the app stops between pages, the marker hasn't moved past this
    /// delete, so it comes again.
    @discardableResult
    func deleteMessages(deletedAt: [String: Date], subscriptionID: UUID) throws -> RemovalResult {
        // The server still returns a deleted message by id, so a late push
        // would bring it back (#99, X-35be865cb4). Behind the floor `upsert`
        // keeps it out by itself. None for a message in the delete's own
        // second: times are whole seconds, so the tombstone would also hold
        // back one republished in that second, and losing a message is worse
        // than an old one returning.
        let floor = try fetchSubscription(subscriptionID)?.newestMessageTime.map(tombstoneFloor) ?? .distantPast
        var result = RemovalResult()
        try forEachRow(
            inSequences: Array(deletedAt.keys), subscriptionID: subscriptionID,
            fetching: [\.subscriptionID, \.sequenceID, \.ntfyID, \.time, \.originalTime, \.attachmentLocalPath]
        ) { page in
            // Not a row newer than the delete: that's a message republished
            // after it, and this is the old delete replayed (#99, X-53ef595877).
            let rows = page.filter { row in deletedAt[row.sequenceID].map { row.orderTime <= $0 } ?? false }
            guard !rows.isEmpty else { return }
            let unpassed = rows.filter { $0.orderTime >= floor }
            try writeTombstones(
                for: unpassed.filter { row in deletedAt[row.sequenceID].map { row.orderTime < $0 } ?? false },
                deletedAt: .now, awaitsServerDelete: false
            )
            // The ones that can come back, so not critical if they do (#119).
            // Deleted even if that can't be recorded: the server says they're gone.
            let untombstoned = unpassed.filter { row in deletedAt[row.sequenceID] == row.orderTime }
            if let time = untombstoned.map(\.time).max() {
                let newest = AlertedMessages.Sent(time: time, originalTime: untombstoned.compactMap(\.originalTime).max())
                _ = try recordForgotten(newest, subscriptionID: subscriptionID)
            }
            result.messageCount += rows.count
            result.attachmentLocalPaths += rows.compactMap(\.attachmentLocalPath)
            for row in rows { modelContext.delete(row) }
        }
        return result
    }

    // MARK: - Deleting by hand (#42)

    func deleteMessages(_ ids: [MessageID], sendsToServer: Bool) throws -> DeletedMessages {
        let now = Date.now
        var deleted = DeletedMessages()
        for (subscriptionID, group) in Dictionary(grouping: ids, by: \.subscriptionID) {
            let rows = try fetchMessages(withNtfyIDs: group.map(\.ntfyID), subscriptionID: subscriptionID).values
            guard !rows.isEmpty else { continue }
            let shared = try sharedSequences(of: Array(rows), subscriptionID: subscriptionID)
            // A server delete names the sequence, so with other messages in
            // it (#124) it would remove them too. Those stay local.
            for isShared in [true, false] {
                try writeTombstones(
                    for: rows.filter { shared.contains($0.sequenceID) == isShared },
                    deletedAt: now, awaitsServerDelete: sendsToServer && !isShared
                )
            }
            for row in rows {
                var record = row.record
                record.sharedSequence = shared.contains(row.sequenceID)
                deleted.records.append(record)
                modelContext.delete(row)
            }
        }
        guard !deleted.isEmpty else { return deleted }
        try modelContext.save()
        return deleted
    }

    func restore(_ deleted: DeletedMessages) throws {
        guard !deleted.isEmpty else { return }
        for (subscriptionID, records) in Dictionary(grouping: deleted.records, by: \.subscriptionID) {
            // Unsubscribed in the meantime: nothing to put them back into.
            guard try fetchSubscription(subscriptionID) != nil else { continue }
            let sequences = records.map(\.sequenceID)
            // Asked first: the lookup saves what's pending, and tombstones
            // mustn't go without their rows coming back.
            let occupied = Set(try fetchNewestRows(sequenceIDs: sequences, subscriptionID: subscriptionID).keys)
            for tombstone in try fetchTombstones(sequenceIDs: sequences, subscriptionID: subscriptionID).values {
                modelContext.delete(tombstone)
            }
            // A sequence that has a row again got an update in between. One
            // that already held others when this row was deleted (#124) is
            // different: they're separate messages, and this one goes back.
            for record in records where record.sharedSequence || !occupied.contains(record.sequenceID) {
                modelContext.insert(Message(record))
            }
        }
        try modelContext.save()
    }

    func pendingDeletes(deletedBefore cutoff: Date, limit: Int, excluding skipped: Set<UUID>) throws -> [PendingDeleteSnapshot] {
        let skipped = Array(skipped)
        var descriptor = FetchDescriptor<DeletedMessage>(
            predicate: #Predicate {
                $0.awaitsServerDelete && $0.deletedAt < cutoff && !skipped.contains($0.subscriptionID)
            },
            sortBy: [SortDescriptor(\.messageTime, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).map {
            PendingDeleteSnapshot(
                subscriptionID: $0.subscriptionID, sequenceID: $0.sequenceID,
                row: .delete(ntfyID: $0.ntfyID, deletedAt: $0.deletedAt)
            )
        }
    }

    func finishPendingDeletes(_ deletes: [PendingDeleteSnapshot]) throws {
        guard !deletes.isEmpty else { return }
        for (subscriptionID, group) in Dictionary(grouping: deletes, by: \.subscriptionID) {
            let done = Set(group.map(\.row))
            // Not one the reader queued since, for an update (#123,
            // F-0d70171d93).
            for tombstone in try fetchTombstones(sequenceIDs: group.map(\.sequenceID), subscriptionID: subscriptionID).values
            where done.contains(.delete(ntfyID: tombstone.ntfyID, deletedAt: tombstone.deletedAt)) {
                tombstone.awaitsServerDelete = false
            }
        }
        try modelContext.save()
    }

    func removeAllPendingDeletes() throws {
        // Finished even if cancelled: one left queued would be sent if the
        // reader turned the setting back on.
        try modelContext.forEachPage(
            matching: #Predicate<DeletedMessage> { $0.awaitsServerDelete },
            fetching: [\.awaitsServerDelete], size: pageSize, finishesIfCancelled: true
        ) { for tombstone in $0 { tombstone.awaitsServerDelete = false } }
    }

    /// In pages, like the server's delete (#124, F-4cf7161758).
    @discardableResult
    func markRead(clearedAt: [String: Date], subscriptionID: UUID) throws -> Bool {
        let now = Date.now
        var markedAny = false
        try forEachRow(
            inSequences: Array(clearedAt.keys), subscriptionID: subscriptionID, unreadOnly: true,
            fetching: [\.sequenceID, \.time, \.originalTime, \.isRead, \.readAt]
        ) { rows in
            for row in rows where !row.isRead {
                guard let clearedAt = clearedAt[row.sequenceID] else { continue }
                // Published after the clear, so the clear was for what this row
                // held before: an update a push stored ahead of a catch-up that
                // then returns the older clear (#99, X-070a4f1124).
                if row.orderTime > clearedAt { continue }
                // The reader's unread came after this clear: most likely the
                // reader's own clear (#28), replayed by a later poll (#34). The
                // clear's time is the server's, in whole seconds, and the
                // unread's is this device's, so a clock skew wider than the gap
                // between the two taps lets the clear through. ntfy's events
                // carry nothing closer to go by.
                if let markedUnreadAt = row.readAt, clearedAt <= markedUnreadAt { continue }
                row.isRead = true
                row.readAt = now
                markedAny = true
            }
        }
        return markedAny
    }

    // MARK: - Read sync (#28)

    func pendingClears(limit: Int, excluding skipped: Set<UUID>) throws -> [PendingClearSnapshot] {
        let skipped = Array(skipped)
        var descriptor = FetchDescriptor<PendingClear>(
            predicate: #Predicate { !skipped.contains($0.subscriptionID) },
            sortBy: [SortDescriptor(\.messageTime, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).map {
            PendingClearSnapshot(
                subscriptionID: $0.subscriptionID, sequenceID: $0.sequenceID, row: .clear($0.persistentModelID)
            )
        }
    }

    func isQueued(_ item: OutboxItem) throws -> Bool {
        let (subscriptionID, sequenceID) = (item.subscriptionID, item.sequenceID)
        // `awaitsServerDelete` in the predicate, not read off the row: this
        // context may still hold the row as it was before the extension, in
        // its own process, stored the update that cancelled it.
        switch item.row {
        case .clear(let id):
            var descriptor = FetchDescriptor<PendingClear>(predicate: #Predicate {
                $0.subscriptionID == subscriptionID && $0.sequenceID == sequenceID
            })
            descriptor.fetchLimit = 1
            return try modelContext.fetch(descriptor).first?.persistentModelID == id
        case .delete(let ntfyID, let deletedAt):
            var descriptor = FetchDescriptor<DeletedMessage>(predicate: #Predicate {
                $0.subscriptionID == subscriptionID && $0.sequenceID == sequenceID && $0.awaitsServerDelete
            })
            descriptor.fetchLimit = 1
            return try modelContext.fetch(descriptor).first.map { $0.ntfyID == ntfyID && $0.deletedAt == deletedAt } ?? false
        }
    }

    func removePendingClears(_ clears: [PendingClearSnapshot]) throws {
        guard !clears.isEmpty else { return }
        for (subscriptionID, group) in Dictionary(grouping: clears, by: \.subscriptionID) {
            let done = Set(group.map(\.row))
            for row in try fetchPendingClears(sequenceIDs: group.map(\.sequenceID), subscriptionID: subscriptionID)
            where done.contains(.clear(row.persistentModelID)) {
                modelContext.delete(row)
            }
        }
        try modelContext.save()
    }

    func removeAllPendingClears() throws {
        guard try modelContext.fetchCount(FetchDescriptor<PendingClear>()) > 0 else { return }
        try modelContext.delete(model: PendingClear.self)
        try modelContext.save()
    }

    @discardableResult
    func setAttachmentLocalPath(_ path: String?, id: MessageID, attachmentURL: String) throws -> Bool {
        guard let row = try fetchMessages(withNtfyIDs: [id.ntfyID], subscriptionID: id.subscriptionID)[id.ntfyID],
              row.attachmentURL == attachmentURL else { return false }
        row.attachmentLocalPath = path
        try modelContext.save()
        return true
    }

    func existingMessageIDs(_ ids: [MessageID]) throws -> Set<MessageID> {
        var existing: Set<MessageID> = []
        for (subscriptionID, group) in Dictionary(grouping: ids, by: \.subscriptionID) {
            let ntfyIDs = group.map(\.ntfyID)
            for start in stride(from: 0, to: ntfyIDs.count, by: Self.fetchBatchSize) {
                let chunk = Array(ntfyIDs[start..<min(start + Self.fetchBatchSize, ntfyIDs.count)])
                var descriptor = FetchDescriptor<Message>(predicate: #Predicate {
                    $0.subscriptionID == subscriptionID && chunk.contains($0.ntfyID)
                })
                // (subscriptionID, ntfyID) is unique.
                descriptor.fetchLimit = chunk.count
                descriptor.propertiesToFetch = [\.subscriptionID, \.ntfyID]
                existing.formUnion(try modelContext.fetch(descriptor).map(\.messageID))
            }
        }
        return existing
    }

    func messagesAwaitingAttachment(
        in subscriptionIDs: Set<UUID>?, now: Date, offset: Int, limit: Int
    ) throws -> PendingAttachmentPage {
        // Expiry is checked after the fetch. An optional date compared inside
        // `#Predicate` is the kind of expression SwiftData has failed to
        // translate at run time (see `messages(matching:)`).
        //
        // Rows the policy never downloads by itself aren't left out here
        // (#82): I14's origin rule (host case, default ports, a trailing dot,
        // the file route) can't be written as a predicate, and a stored flag
        // would go stale when a server's accepted `base_url` changes. A page
        // of these fields is what each of them costs instead. The model id
        // breaks ties in time, as in `messages(matching:)`.
        let isEverywhere = subscriptionIDs == nil
        let ids = Array(subscriptionIDs ?? [])
        var descriptor = FetchDescriptor<Message>(
            predicate: #Predicate {
                $0.attachmentURL != nil && $0.attachmentLocalPath == nil
                    && (isEverywhere || ids.contains($0.subscriptionID))
            },
            sortBy: [SortDescriptor(\.time, order: .reverse), SortDescriptor(\.persistentModelID)]
        )
        descriptor.fetchOffset = max(offset, 0)
        descriptor.fetchLimit = max(limit, 1)
        descriptor.propertiesToFetch = [
            \.subscriptionID, \.ntfyID, \.time, \.isRead,
            \.attachmentName, \.attachmentType, \.attachmentSize, \.attachmentExpires, \.attachmentURL,
        ]
        let rows = try modelContext.fetch(descriptor)
        let items = rows.compactMap { row -> PendingAttachment? in
            guard let url = row.attachmentURL, row.attachmentExpires.map({ $0 > now }) ?? true else { return nil }
            return PendingAttachment(
                id: row.messageID,
                time: row.time,
                isRead: row.isRead,
                attachment: AttachmentSnapshot(
                    name: row.attachmentName ?? "attachment",
                    type: row.attachmentType,
                    size: row.attachmentSize,
                    expires: row.attachmentExpires,
                    url: url,
                    localPath: nil
                )
            )
        }
        return PendingAttachmentPage(items: items, fetched: rows.count)
    }

    /// Throws if cancelled, and never returns some of the paths: the orphan
    /// sweep deletes every file that isn't in the answer (#117).
    func attachmentLocalPaths() throws -> Set<String> {
        var paths: Set<String> = []
        try modelContext.forEachPage(
            matching: #Predicate<Message> { $0.attachmentLocalPath != nil },
            fetching: [\.attachmentLocalPath], size: pageSize
        ) { paths.formUnion($0.compactMap(\.attachmentLocalPath)) }
        return paths
    }

    func clearAttachmentLocalPaths(_ paths: Set<String>) throws {
        guard !paths.isEmpty else { return }
        // Matched after the fetch: a `contains` through an optional is the
        // kind of predicate SwiftData has failed to translate at run time.
        //
        // In pages because it can be every row: a backup leaves the files out,
        // so after a restore they're all missing (#117).
        try modelContext.forEachPage(
            matching: #Predicate<Message> { $0.attachmentLocalPath != nil },
            fetching: [\.attachmentLocalPath], size: pageSize
        ) { rows in
            for row in rows where row.attachmentLocalPath.map(paths.contains) ?? false { row.attachmentLocalPath = nil }
        }
    }

    func lastMessageID(for subscriptionID: UUID) throws -> String? {
        try requireSubscription(subscriptionID).newestMessageID
    }

    func resumeSync(after event: NtfyMessage, subscriptionID: UUID) throws {
        guard Message.hasStorableIDs(event) else { return }
        let subscription = try requireSubscription(subscriptionID)
        guard subscription.newestMessageTime.map({ event.time >= $0 }) ?? true else { return }
        subscription.newestMessageID = event.id
        try modelContext.save()
    }

    @discardableResult
    func prune(_ rules: RetentionRules, now: Date) throws -> RemovalResult {
        var result = RemovalResult()
        let readOnly = rules.keepsUnread
        result.merge(try deleteOrphans())
        for subscription in try fetchSubscriptions() {
            guard let cutoff = rules.messageCutoff(overrideDays: subscription.retentionOverrideDays, now: now) else {
                continue
            }
            result.merge(try deleteMessages(subscriptionID: subscription.id, olderThan: cutoff, readOnly: readOnly))
        }
        // After retention, which may already have brought a topic under the
        // cap, and for every topic, including one kept forever (#52).
        for subscription in try fetchSubscriptions() {
            result.merge(try trimRows(subscriptionID: subscription.id, keeping: rules.messagesPerTopic))
        }

        // Files that age out before their message (#11). Run after the
        // deletes, so a message that just went isn't fetched again here.
        if let cutoff = rules.attachmentCutoff(now: now) {
            result.attachmentLocalPaths += try clearAgedOutPaths(before: cutoff, readOnly: readOnly)
        }
        try modelContext.save()
        try alerted?.removeExpired(followed: Set(fetchSubscriptions().compactMap(alertTopicKey)))
        return result
    }

    /// Takes the downloaded file off every message older than `cutoff`, in
    /// pages of light rows (#105, F-0b4ae236dd). One fetch of whole rows took
    /// about 60 KB each, across every topic.
    ///
    /// If a later page fails, the files of the earlier ones go in the launch
    /// sweep. A cancel returns what's done so far, and the next prune goes on.
    private func clearAgedOutPaths(before cutoff: Date, readOnly: Bool) throws -> [String] {
        let agedOut = #Predicate<Message> { message in
            message.attachmentLocalPath != nil
                && message.time < cutoff
                && (!readOnly || message.isRead)
        }
        var paths: [String] = []
        largestPrunePage = 0
        do {
            largestPrunePage = try modelContext.forEachPage(
                matching: agedOut, fetching: [\.attachmentLocalPath], size: pageSize
            ) { rows in
                paths += rows.compactMap(\.attachmentLocalPath)
                for row in rows { row.attachmentLocalPath = nil }
            }
        } catch is CancellationError {}
        return paths
    }

    /// The downloaded files of the messages matching `predicate`, for a bulk
    /// delete, which returns nothing. Finished even if cancelled: the caller
    /// has often deleted other rows by now, and would lose their files too.
    private func attachmentPaths(matching predicate: Predicate<Message>) throws -> [String] {
        var paths: [String] = []
        try modelContext.forEachPage(
            matching: predicate, fetching: [\.attachmentLocalPath], size: pageSize, finishesIfCancelled: true
        ) { paths += $0.compactMap(\.attachmentLocalPath) }
        return paths
    }

    @discardableResult
    func trim(subscriptionID: UUID, keeping limit: Int) throws -> RemovalResult {
        let result = try trimRows(subscriptionID: subscriptionID, keeping: limit)
        guard result.messageCount > 0 else { return result }
        try modelContext.save()
        return result
    }

    @discardableResult
    func deleteAllRead() throws -> RemovalResult {
        var result = RemovalResult()
        for subscription in try fetchSubscriptions() {
            result.merge(try deleteMessages(subscriptionID: subscription.id, olderThan: nil, readOnly: true))
        }
        try modelContext.save()
        return result
    }

    func messageCounts() throws -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for subscription in try fetchSubscriptions() {
            let id = subscription.id
            counts[id] = try modelContext.fetchCount(FetchDescriptor<Message>(
                predicate: #Predicate { $0.subscriptionID == id }
            ))
        }
        return counts
    }

    // MARK: - Helpers

    /// Deletes messages, queued clears and tombstones whose topic is gone
    /// (#103, X-8c0c495679). The extension checks the topic and stores its
    /// message in its own process, so a removal can land between the two.
    /// Everything else that deletes in bulk goes topic by topic, and never
    /// reached what that left. The caller saves, and has nothing pending.
    private func deleteOrphans() throws -> RemovalResult {
        let followed = try fetchSubscriptions().map(\.id)
        let orphans = #Predicate<Message> { !followed.contains($0.subscriptionID) }
        let count = try modelContext.fetchCount(FetchDescriptor(predicate: orphans))
        var paths: [String] = []
        if count > 0 {
            paths = try attachmentPaths(matching: #Predicate {
                !followed.contains($0.subscriptionID) && $0.attachmentLocalPath != nil
            })
            try modelContext.delete(model: Message.self, where: orphans)
        }
        try modelContext.delete(model: PendingClear.self, where: #Predicate { !followed.contains($0.subscriptionID) })
        try modelContext.delete(model: DeletedMessage.self, where: #Predicate { !followed.contains($0.subscriptionID) })
        return RemovalResult(messageCount: count, attachmentLocalPaths: paths)
    }

    /// The cap (#52), as batch deletes by time, so a store far over it (one
    /// from before the cap, or a flood the extension stored) is trimmed
    /// without loading its rows: the extension has little memory to spare.
    ///
    /// Two passes. Read messages first: the boundary is the time of the
    /// oldest read message that stays, and everything read before it goes. If
    /// there weren't enough read messages, the second pass does the same over
    /// every message, which takes the oldest unread ones. The caller saves.
    ///
    /// **No tombstones (#84).** The reader didn't delete these rows, and a
    /// server that repeats one `time` holds the marker still, so each trim
    /// left tombstones the marker never passed: about one per new message once
    /// the topic was full, with no bound (F-c141321c79). A trimmed row behind
    /// the marker is kept out by `upsert`. One in the marker's own second
    /// that comes back is the oldest of the topic and goes at the next trim.
    /// It comes back unread, so the alert record is told first (#119,
    /// X-46b70fe351). If that fails, nothing is trimmed until the next write.
    ///
    /// **Ties go by identity (#72).** A strict `<` keeps every message in the
    /// boundary's second. The server picks `time`, so a flood that gives every
    /// message the same one left the batch delete with nothing to match, and
    /// the cap bounded nothing (audit finding F-6cd1d9c628). What's still
    /// over after the batch delete goes by row, oldest first by
    /// `(time, ntfyID)`: only the ids are fetched, and in sync the leftover
    /// is at most two of its chunks (#105).
    private func trimRows(subscriptionID: UUID, keeping limit: Int) throws -> RemovalResult {
        var result = RemovalResult()
        func excessCount() throws -> Int {
            try modelContext.fetchCount(FetchDescriptor<Message>(
                predicate: #Predicate { $0.subscriptionID == subscriptionID }
            )) - max(limit, 0)
        }
        for readOnly in [true, false] {
            let excess = try excessCount()
            guard excess > 0 else { break }
            var oldestKept = FetchDescriptor<Message>(
                predicate: #Predicate { message in
                    message.subscriptionID == subscriptionID && (!readOnly || message.isRead)
                },
                sortBy: [SortDescriptor(\.time)]
            )
            oldestKept.fetchOffset = excess
            oldestKept.fetchLimit = 1
            oldestKept.propertiesToFetch = [\.time]
            // No row at that offset: there are no more read messages than
            // the excess, so every one of them goes.
            let cutoff = try modelContext.fetch(oldestKept).first?.time ?? .distantFuture
            result.merge(try deleteMessages(
                subscriptionID: subscriptionID, olderThan: cutoff, readOnly: readOnly, leaves: .forgottenTime
            ))

            let tied = try excessCount()
            guard tied > 0 else { break }
            var oldest = FetchDescriptor<Message>(
                predicate: #Predicate { message in
                    message.subscriptionID == subscriptionID && (!readOnly || message.isRead)
                },
                sortBy: [SortDescriptor(\.time), SortDescriptor(\.ntfyID)]
            )
            oldest.fetchLimit = tied
            oldest.propertiesToFetch = [\.ntfyID]
            // In batches, like every other id list here (F-e54ed3667a). OS
            // 27's SQLite took 32,990 ids in one predicate in
            // `TombstoneLifecycleTests`, but nothing promises the next one
            // will, and a throw here stops retention for every topic.
            let ids = try modelContext.fetch(oldest).map(\.ntfyID)
            for start in stride(from: 0, to: ids.count, by: Self.fetchBatchSize) {
                let batch = Array(ids[start..<min(start + Self.fetchBatchSize, ids.count)])
                result.merge(try deleteMessages(
                    subscriptionID: subscriptionID, ntfyIDs: batch, readOnly: readOnly, leaves: .forgottenTime
                ))
            }
        }
        return result
    }

    /// What a bulk delete leaves, so a message it took can't come back as a
    /// new one.
    private enum Trace {
        /// Retention and Delete All Read.
        case tombstones
        /// The cap: only the alert record's forgotten-through time.
        case forgottenTime
        /// A removed topic, which `recordRemoval` has covered.
        case nothing
    }

    /// Deletes a subscription's messages: all of them, only those older than
    /// `cutoff`, only those in `ntfyIDs` (the cap's ties, #72), and with
    /// `readOnly`, only read ones. Collects the attachment
    /// paths first, because a bulk delete runs against the store and returns
    /// nothing.
    ///
    /// The caller saves. `delete(model:where:)` only sees saved rows, which is
    /// fine here: every public method saves before it returns, so there are no
    /// pending changes when this runs.
    ///
    /// With `.tombstones` (retention and Delete All Read), a deleted
    /// message the marker hasn't passed by `lateArrivalAllowance` gets a
    /// tombstone, for the same reason a reader's delete does (#42): a push put it there, and the next
    /// catch-up would fetch it again. Usually none: the marker is normally
    /// past anything old enough to prune or already read.
    private func deleteMessages(
        subscriptionID: UUID,
        olderThan cutoff: Date? = nil,
        ntfyIDs: [String]? = nil,
        readOnly: Bool = false,
        leaves trace: Trace = .tombstones
    ) throws -> RemovalResult {
        let anyAge = cutoff == nil
        let cutoff = cutoff ?? .distantPast
        let anyID = ntfyIDs == nil
        let ntfyIDs = ntfyIDs ?? []
        let predicate = #Predicate<Message> { message in
            message.subscriptionID == subscriptionID
                && (anyAge || message.time < cutoff)
                && (anyID || ntfyIDs.contains(message.ntfyID))
                && (!readOnly || message.isRead)
        }

        let count = try modelContext.fetchCount(FetchDescriptor(predicate: predicate))
        guard count > 0 else { return RemovalResult() }

        if trace == .forgottenTime, let newest = try newestSent(matching: predicate),
           try !recordForgotten(newest, subscriptionID: subscriptionID) {
            return RemovalResult()
        }

        // Written and saved before the delete, a page at a time (#117), so if
        // the app stops anywhere in between, no message is gone without its
        // tombstone. One for a message that's still stored holds nothing back.
        // Saved also because a batch delete only sees saved rows.
        if trace == .tombstones {
            let marker = try fetchSubscription(subscriptionID)?.newestMessageTime
            let anyTime = marker == nil
            let since = marker.map(tombstoneFloor) ?? .distantPast
            let owed = #Predicate<Message> { message in
                message.subscriptionID == subscriptionID
                    && (anyAge || message.time < cutoff)
                    && (anyID || ntfyIDs.contains(message.ntfyID))
                    && (!readOnly || message.isRead)
                    && (anyTime || message.time >= since || message.originalTime != nil)
            }
            // Not whole rows (#84): bodies and attachment fields aren't needed
            // for a tombstone.
            try modelContext.forEachPage(
                matching: owed,
                fetching: [\.subscriptionID, \.sequenceID, \.ntfyID, \.time, \.originalTime],
                size: pageSize,
                finishesIfCancelled: true
            ) { rows in
                // By `orderTime`, which a predicate can't compute: a message
                // from the future stays ahead of the marker (#116).
                let unpassed = rows.map(\.tombstoneKey).filter { $0.orderTime >= since }
                try writeTombstones(for: unpassed, deletedAt: .now, awaitsServerDelete: false)
            }
        }

        let paths = try attachmentPaths(matching: #Predicate { message in
            message.subscriptionID == subscriptionID
                && (anyAge || message.time < cutoff)
                && (anyID || ntfyIDs.contains(message.ntfyID))
                && (!readOnly || message.isRead)
                && message.attachmentLocalPath != nil
        })

        try modelContext.delete(model: Message.self, where: predicate)
        return RemovalResult(messageCount: count, attachmentLocalPaths: paths)
    }

    /// Queues a clear for each row's sequence, once (#28). The caller saves,
    /// in the same save as the read state, so a read is never stored without
    /// its clear or the other way round.
    private func enqueueClears(for rows: [Message]) throws {
        for (subscriptionID, group) in Dictionary(grouping: rows, by: \.subscriptionID) {
            var queued = Set(try fetchPendingClears(sequenceIDs: group.map(\.sequenceID), subscriptionID: subscriptionID)
                .map(\.sequenceID))
            for row in group where queued.insert(row.sequenceID).inserted {
                modelContext.insert(PendingClear(subscriptionID: subscriptionID, sequenceID: row.sequenceID, messageTime: row.time))
            }
            try dropClearsOverLimit(subscriptionID: subscriptionID)
        }
    }

    /// Holds a topic to `clearsPerTopic` queued clears, dropping the oldest
    /// messages' first (#105, F-79b0e788af). A server that keeps refusing them
    /// kept every one, long after the cap had trimmed the messages. The caller
    /// saves. Deleted one by one: the new ones are still unsaved.
    private func dropClearsOverLimit(subscriptionID: UUID) throws {
        let queued = #Predicate<PendingClear> { $0.subscriptionID == subscriptionID }
        let excess = try modelContext.fetchCount(FetchDescriptor(predicate: queued)) - max(clearsPerTopic, 0)
        guard excess > 0 else { return }
        var oldest = FetchDescriptor(
            predicate: queued,
            sortBy: [SortDescriptor(\.messageTime), SortDescriptor(\.sequenceID)]
        )
        oldest.fetchLimit = excess
        for clear in try modelContext.fetch(oldest) { modelContext.delete(clear) }
    }

    /// Drops the queued clears for these rows' sequences. The caller saves.
    private func dropClears(for rows: [Message]) throws {
        for (subscriptionID, group) in Dictionary(grouping: rows, by: \.subscriptionID) {
            for row in try fetchPendingClears(sequenceIDs: group.map(\.sequenceID), subscriptionID: subscriptionID) {
                modelContext.delete(row)
            }
        }
    }

    /// Tombstones for deleted rows (#42), one per sequence. A sequence
    /// deleted again (an update came through after an earlier delete) keeps
    /// its row, moved up to the newer time. A server delete already queued
    /// stays queued. The caller saves.
    private func writeTombstones(for rows: [Message], deletedAt: Date, awaitsServerDelete: Bool) throws {
        try writeTombstones(for: rows.map(\.tombstoneKey), deletedAt: deletedAt, awaitsServerDelete: awaitsServerDelete)
    }

    private func writeTombstones(for rows: [TombstoneKey], deletedAt: Date, awaitsServerDelete: Bool) throws {
        for (subscriptionID, group) in Dictionary(grouping: rows, by: \.subscriptionID) {
            var existing = try fetchTombstones(sequenceIDs: group.map(\.sequenceID), subscriptionID: subscriptionID)
            for row in group {
                if let tombstone = existing[row.sequenceID] {
                    if row.orderTime >= tombstone.orderTime {
                        tombstone.messageTime = row.time
                        tombstone.originalTime = row.originalTime
                        tombstone.ntfyID = row.ntfyID
                    }
                    tombstone.deletedAt = deletedAt
                    tombstone.awaitsServerDelete = tombstone.awaitsServerDelete || awaitsServerDelete
                } else {
                    let tombstone = DeletedMessage(
                        subscriptionID: subscriptionID,
                        sequenceID: row.sequenceID,
                        ntfyID: row.ntfyID,
                        messageTime: row.time,
                        originalTime: row.originalTime,
                        deletedAt: deletedAt,
                        awaitsServerDelete: awaitsServerDelete
                    )
                    modelContext.insert(tombstone)
                    existing[row.sequenceID] = tombstone
                }
            }
            try dropTombstonesOverLimit(subscriptionID: subscriptionID)
        }
    }

    /// Holds a topic to `tombstonesPerTopic` tombstones without a server
    /// delete to send, dropping the oldest messages' first (#84). Retention
    /// and Delete All Read leave one for each row at or after the marker,
    /// and a server that repeats one `time` keeps the marker from passing
    /// them, so without this the table grew by every message it sent
    /// (F-c141321c79). Queued server deletes are the reader's own, one tap
    /// each, and stay until sent. The caller saves.
    ///
    /// Fetched and deleted one by one, for the reason `dropPassedTombstones`
    /// gives: the new tombstones are still unsaved.
    private func dropTombstonesOverLimit(subscriptionID: UUID) throws {
        let droppable = #Predicate<DeletedMessage> { $0.subscriptionID == subscriptionID && !$0.awaitsServerDelete }
        let excess = try modelContext.fetchCount(FetchDescriptor(predicate: droppable)) - max(tombstonesPerTopic, 0)
        guard excess > 0 else { return }
        var oldest = FetchDescriptor(
            predicate: droppable,
            sortBy: [SortDescriptor(\.messageTime), SortDescriptor(\.sequenceID)]
        )
        oldest.fetchLimit = excess
        oldest.propertiesToFetch = [\.messageTime, \.originalTime]
        let dropped = try modelContext.fetch(oldest)
        // Without its tombstone a message can come back unread, so the alert
        // record is told first (#119). If that fails, they stay for now.
        let newest = AlertedMessages.Sent(
            time: dropped.map(\.messageTime).max() ?? .distantPast,
            originalTime: dropped.compactMap(\.originalTime).max()
        )
        guard try recordForgotten(newest, subscriptionID: subscriptionID) else { return }
        for tombstone in dropped { modelContext.delete(tombstone) }
    }

    // MARK: The alert record (#119)

    /// The topic's name in the alert record.
    private func alertTopicKey(_ subscription: Subscription) -> String? {
        guard let address = try? fetchServer(subscription.serverID)?.baseURL,
              let server = try? NtfyServerURL(address) else { return nil }
        return AlertedMessages.topicKey(server: server, topic: subscription.topic)
    }

    /// Tells the alert record that messages up to `newest` are about to be
    /// forgotten. False when it couldn't be written down.
    private func recordForgotten(_ newest: AlertedMessages.Sent, subscriptionID: UUID) throws -> Bool {
        guard let alerted, let key = try fetchSubscription(subscriptionID).flatMap(alertTopicKey) else { return true }
        return alerted.forget(through: newest, topic: key)
    }

    /// Everything known about a topic goes with it: its rows, its tombstones
    /// and its marker, which stands for what was deleted before them. Added
    /// again, it would take them all for new (X-d49a274632). The topic is
    /// removed even if this can't be written down: the reader asked for that.
    private func recordRemoval(of subscription: Subscription) throws {
        guard let alerted, let key = alertTopicKey(subscription) else { return }
        let id = subscription.id
        var newestTombstone = FetchDescriptor<DeletedMessage>(
            predicate: #Predicate { $0.subscriptionID == id },
            sortBy: [SortDescriptor(\.messageTime, order: .reverse)]
        )
        newestTombstone.fetchLimit = 1
        var futureTombstone = FetchDescriptor<DeletedMessage>(
            predicate: #Predicate { $0.subscriptionID == id && $0.originalTime != nil },
            sortBy: [SortDescriptor(\.originalTime, order: .reverse)]
        )
        futureTombstone.fetchLimit = 1
        let rows = try newestSent(matching: #Predicate { $0.subscriptionID == id })
        let times = [
            rows?.time, subscription.newestMessageTime, try modelContext.fetch(newestTombstone).first?.messageTime,
        ].compactMap(\.self)
        let originalTimes = [
            rows?.originalTime, try modelContext.fetch(futureTombstone).first?.originalTime,
        ].compactMap(\.self)
        let newest = times.max().map { AlertedMessages.Sent(time: $0, originalTime: originalTimes.max()) }
        _ = alerted.forget(through: newest, topic: key, isRemoved: true)
    }

    /// The newest time, and the newest original time, of the rows matching
    /// `predicate`. They can be two different rows'.
    private func newestSent(matching predicate: Predicate<Message>) throws -> AlertedMessages.Sent? {
        var newest = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.time, order: .reverse)])
        newest.fetchLimit = 1
        newest.propertiesToFetch = [\.time]
        guard let time = try modelContext.fetch(newest).first?.time else { return nil }
        var future = FetchDescriptor<Message>(
            predicate: #Predicate { predicate.evaluate($0) && $0.originalTime != nil },
            sortBy: [SortDescriptor(\.originalTime, order: .reverse)]
        )
        future.fetchLimit = 1
        future.propertiesToFetch = [\.originalTime]
        return AlertedMessages.Sent(time: time, originalTime: try modelContext.fetch(future).first?.originalTime)
    }

    /// The oldest message time tombstones have to cover, for a topic whose
    /// sync marker is at `marker`. `upsert` keeps out anything older that
    /// isn't stored, and lets anything newer in, so writing and expiring
    /// tombstones must both use this same line (#84, #99).
    ///
    /// The marker counts as no later than a message stored now could be
    /// (#116). Its own time was limited when it was stored, but the device's
    /// clock can be put back afterwards, and a line in the future would keep
    /// out every new message.
    private func tombstoneFloor(marker: Date) -> Date {
        min(marker, now().addingTimeInterval(Self.futureAllowance)).addingTimeInterval(-Self.lateArrivalAllowance)
    }

    /// Tombstones the sync marker has passed by `lateArrivalAllowance`:
    /// `upsert` keeps those messages out without one. Not those with a server
    /// delete to send. The caller saves.
    ///
    /// Fetched and deleted one by one, not with `delete(model:where:)`: this
    /// runs inside `upsert`, before its save, and a batch delete only sees
    /// saved rows (see `deleteMessages(subscriptionID:…)`). Running one there
    /// with the upsert's rows pending broke the last-read marker's next write
    /// in `LastReadTests`. There are rarely more than a handful, and never
    /// more than `tombstonesPerTopic` plus the reader's queued server deletes
    /// (#84). Only the app's sync moves the marker, so the extension never
    /// runs this.
    private func dropPassedTombstones(subscriptionID: UUID, marker: Date) throws {
        let floor = tombstoneFloor(marker: marker)
        // By `orderTime`, spelled out for the store: a message from the
        // future, delivered again, is still ahead of the marker, so only its
        // tombstone keeps it out (#116). In the predicate, so those aren't
        // loaded again every time the marker moves (#117).
        var passed = FetchDescriptor<DeletedMessage>(predicate: #Predicate {
            $0.subscriptionID == subscriptionID && !$0.awaitsServerDelete
                && ($0.originalTime ?? $0.messageTime) < floor
        })
        passed.propertiesToFetch = [\.messageTime]
        // A limit, because there can briefly be more: the reader's queued
        // deletes join once sent, and a trim waits while the alert record
        // can't be written. The rest go when the marker next moves (#124).
        passed.fetchLimit = max(tombstonesPerTopic, 1)
        for tombstone in try modelContext.fetch(passed) { modelContext.delete(tombstone) }
    }

    /// A gone subscription's tombstones. The caller saves.
    private func deleteTombstones(subscriptionID: UUID) throws {
        try modelContext.delete(model: DeletedMessage.self, where: #Predicate { $0.subscriptionID == subscriptionID })
    }

    /// A subscription's tombstones for these sequences, keyed by sequence.
    private func fetchTombstones(sequenceIDs: [String], subscriptionID: UUID) throws -> [String: DeletedMessage] {
        var found: [String: DeletedMessage] = [:]
        let unique = Array(Set(sequenceIDs))
        for start in stride(from: 0, to: unique.count, by: Self.fetchBatchSize) {
            let batch = Array(unique[start..<min(start + Self.fetchBatchSize, unique.count)])
            // fetch-rule: unique by topic and sequence, so one row an id, and callers pass a sync batch, a page or the reader's taps
            for tombstone in try modelContext.fetch(FetchDescriptor<DeletedMessage>(predicate: #Predicate {
                $0.subscriptionID == subscriptionID && batch.contains($0.sequenceID)
            })) {
                found[tombstone.sequenceID] = tombstone
            }
        }
        return found
    }

    /// A gone subscription's queued clears. The caller saves.
    private func deletePendingClears(subscriptionID: UUID) throws {
        try modelContext.delete(model: PendingClear.self, where: #Predicate { $0.subscriptionID == subscriptionID })
    }

    private func fetchPendingClears(sequenceIDs: [String], subscriptionID: UUID) throws -> [PendingClear] {
        var found: [PendingClear] = []
        let unique = Array(Set(sequenceIDs))
        for start in stride(from: 0, to: unique.count, by: Self.fetchBatchSize) {
            let batch = Array(unique[start..<min(start + Self.fetchBatchSize, unique.count)])
            // fetch-rule: unique by topic and sequence, so one row an id, and callers pass a sync batch, a page or the reader's taps
            found += try modelContext.fetch(FetchDescriptor<PendingClear>(predicate: #Predicate {
                $0.subscriptionID == subscriptionID && batch.contains($0.sequenceID)
            }))
        }
        return found
    }

    /// `scope`'s messages, optionally unread only and up to a cutoff, less any
    /// in `excluded` subscriptions.
    ///
    /// **One predicate per kind of scope**, not one with a term per field.
    /// A `(anyPriority || priority == p)` term on every query cost the topic
    /// page about half again on the 10,000-message fixture (#41), so Unread
    /// and a topic keep exactly the predicates they had before, and only a
    /// priority inbox says `priority`. The values are captured as plain
    /// constants because `#Predicate` can't switch on an enum. The exclusion
    /// wraps the rest, and only when there's something to exclude.
    private func messagePredicate(
        _ scope: MessageScope,
        unreadOnly: Bool,
        through cutoff: Date? = nil,
        excluding excluded: [UUID] = []
    ) -> Predicate<Message> {
        let anyReadState = !unreadOnly
        let until = cutoff ?? .distantFuture
        let hasCutoff = cutoff != nil
        let base: Predicate<Message>
        switch scope {
        case .all, .subscription:
            let anySubscription = scope == .all
            let subscriptionID: UUID = if case .subscription(let id) = scope { id } else { UUID() }
            if hasCutoff {
                base = #Predicate { message in
                    (anySubscription || message.subscriptionID == subscriptionID)
                        && (anyReadState || !message.isRead)
                        && message.time <= until
                }
            } else {
                base = #Predicate { message in
                    (anySubscription || message.subscriptionID == subscriptionID)
                        && (anyReadState || !message.isRead)
                }
            }
        case .priority(let priority):
            if hasCutoff {
                base = #Predicate { message in
                    message.priority == priority
                        && (anyReadState || !message.isRead)
                        && message.time <= until
                }
            } else {
                base = #Predicate { message in
                    message.priority == priority && (anyReadState || !message.isRead)
                }
            }
        }
        guard !excluded.isEmpty else { return base }
        return #Predicate { message in
            base.evaluate(message) && !excluded.contains(message.subscriptionID)
        }
    }

    /// The muted subscriptions, for a priority inbox that leaves them out
    /// (#41). Read here rather than passed in, so the inbox and its count
    /// agree with the store's own idea of what's muted.
    private func mutedSubscriptionIDs() throws -> [UUID] {
        // fetch-rule: the topics the reader added
        try modelContext.fetch(FetchDescriptor<Subscription>(predicate: #Predicate { $0.isMuted })).map(\.id)
    }

    private func fetchServer(_ id: UUID) throws -> Server? {
        var descriptor = FetchDescriptor<Server>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func fetchSubscriptions() throws -> [Subscription] {
        // fetch-rule: the topics the reader added
        try modelContext.fetch(FetchDescriptor<Subscription>(
            sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)]
        ))
    }

    private func fetchSubscription(_ id: UUID) throws -> Subscription? {
        var descriptor = FetchDescriptor<Subscription>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func requireSubscription(_ id: UUID) throws -> Subscription {
        guard let subscription = try fetchSubscription(id) else {
            throw PersistenceError.subscriptionNotFound(id)
        }
        return subscription
    }

    /// A subscription's messages with the given ntfy ids, keyed by ntfy id,
    /// fetched in batches.
    private func fetchMessages(withNtfyIDs ids: [String], subscriptionID: UUID) throws -> [String: Message] {
        var found: [String: Message] = [:]
        let unique = Array(Set(ids))
        for start in stride(from: 0, to: unique.count, by: Self.fetchBatchSize) {
            let batch = Array(unique[start..<min(start + Self.fetchBatchSize, unique.count)])
            // fetch-rule: unique by topic and ntfy id, so one row an id, and callers pass a sync batch or what the reader tapped or has on screen
            let descriptor = FetchDescriptor<Message>(predicate: #Predicate {
                $0.subscriptionID == subscriptionID && batch.contains($0.ntfyID)
            })
            for message in try modelContext.fetch(descriptor) {
                found[message.ntfyID] = message
            }
        }
        return found
    }

    /// Whether a message that isn't stored is older than the row its sequence
    /// already has (#99). The one place `upsert` decides order.
    ///
    /// ntfy's times are whole seconds, so two updates can share one. The one
    /// that arrives last wins, because that's the server's order; a replay
    /// inside that second can still roll the row back. The sequence's
    /// original (its id is the sequence id) came before every update, so it
    /// loses a tie.
    private static func isSuperseded(_ message: NtfyMessage, by row: Message) -> Bool {
        message.time < row.orderTime || (message.time == row.orderTime && message.id == message.effectiveSequenceID)
    }

    /// The newest stored row of each sequence, holding one page of rows and
    /// one row a sequence at a time (#124, F-4cf7161758).
    ///
    /// New rows can't share a sequence: a message delivered again keeps the
    /// one it was stored in. Rows that already do are left alone, because they
    /// are separate messages, and an update rewrites the newest.
    ///
    /// Only the columns that pick the row. SwiftData loads the rest of the one
    /// an update goes on to rewrite.
    private func fetchNewestRows(sequenceIDs: [String], subscriptionID: UUID) throws -> [String: Message] {
        var newest: [String: Message] = [:]
        try forEachRow(
            inSequences: sequenceIDs, subscriptionID: subscriptionID,
            fetching: [\.subscriptionID, \.sequenceID, \.ntfyID, \.time, \.originalTime, \.isRead]
        ) { rows in
            for row in rows {
                if let held = newest[row.sequenceID], held.orderTime >= row.orderTime { continue }
                newest[row.sequenceID] = row
            }
        }
        return newest
    }

    /// The sequences of `rows` that hold other rows besides.
    private func sharedSequences(of rows: [Message], subscriptionID: UUID) throws -> Set<String> {
        var shared: Set<String> = []
        for (sequenceID, group) in Dictionary(grouping: rows, by: \.sequenceID) {
            let count = try modelContext.fetchCount(FetchDescriptor<Message>(
                predicate: #Predicate { $0.subscriptionID == subscriptionID && $0.sequenceID == sequenceID }
            ))
            if count > group.count { shared.insert(sequenceID) }
        }
        return shared
    }

    /// Rows a lookup by sequence holds at a time (#124). Smaller than
    /// `pageSize` because the extension does it for every push: over 10,000
    /// rows in one sequence on macOS, one update took 12 MB with pages of
    /// 1,000 and 7 to 8 MB with pages of 200, in the same quarter second.
    private static let sequencePageSize = 200

    /// Every row in these sequences, a page at a time (#124, F-4cf7161758). A
    /// server once decided how many share one. `body` may change or delete
    /// them, and each page is saved. Finished even if cancelled: an event half
    /// applied would be worse.
    private func forEachRow(
        inSequences ids: [String],
        subscriptionID: UUID,
        unreadOnly: Bool = false,
        fetching properties: [PartialKeyPath<Message>],
        _ body: ([Message]) throws -> Void
    ) throws {
        largestSequencePage = 0
        let anyReadState = !unreadOnly
        let unique = Array(Set(ids))
        for start in stride(from: 0, to: unique.count, by: Self.fetchBatchSize) {
            let batch = Array(unique[start..<min(start + Self.fetchBatchSize, unique.count)])
            let largest = try modelContext.forEachPage(
                matching: #Predicate<Message> {
                    $0.subscriptionID == subscriptionID && batch.contains($0.sequenceID)
                        && (anyReadState || !$0.isRead)
                },
                fetching: properties, size: min(pageSize, Self.sequencePageSize), finishesIfCancelled: true, body
            )
            largestSequencePage = max(largestSequencePage, largest)
        }
    }
}

nonisolated extension Subscription {
    /// The one place the marker moves, so "forward only" holds for every
    /// caller (#8). Returns whether it moved.
    @discardableResult
    func advanceLastRead(to message: Message) -> Bool {
        if let current = lastReadAt, message.time <= current { return false }
        lastReadMessageID = message.ntfyID
        lastReadAt = message.time
        return true
    }
}

nonisolated extension RemovalResult {
    mutating func merge(_ other: RemovalResult) {
        messageCount += other.messageCount
        attachmentLocalPaths += other.attachmentLocalPaths
    }
}

nonisolated private extension Message {
    /// The columns a tombstone needs (#84).
    var tombstoneKey: SwiftDataStore.TombstoneKey {
        SwiftDataStore.TombstoneKey(
            subscriptionID: subscriptionID, sequenceID: sequenceID, ntfyID: ntfyID, time: time, originalTime: originalTime
        )
    }
}
