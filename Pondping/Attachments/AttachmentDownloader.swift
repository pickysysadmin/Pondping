//
//  AttachmentDownloader.swift
//  Pondping
//

import Foundation
import Observation

/// Downloads attachments as messages arrive and keeps them until the message
/// goes (#10). This is the fix for the official app's "Expired" by morning
/// (ntfy-ios PR 56): the server's `attachment.expires` only says when the
/// server stops serving the file. The local copy stays until the message
/// itself is deleted or pruned (#11).
///
/// **Every download comes from the store's queue.** Sync calls `requestSweep()`
/// after it writes messages, and the queue is whatever
/// `messagesAwaitingAttachment` returns, so a catch-up, the live stream, a
/// policy change and a relaunch after a failed download all take the same
/// path. Each server's files download one at a time, newest message first:
/// there's no hurry, and one at a time keeps a phone's first sync of a busy
/// topic from opening dozens of connections. Servers don't wait for each
/// other (#114).
///
/// Main-actor and `@Observable`, so the detail view can show a download in
/// progress. The network and disk work runs off the main actor inside
/// `AttachmentFetcher`. The extension (#12) uses `AttachmentPolicy`,
/// `AttachmentFetcher` and `AttachmentFiles` directly.
@MainActor
@Observable
final class AttachmentDownloader {

    /// What's happening to one message's attachment right now. Absent means
    /// nothing is.
    nonisolated enum Activity: Sendable, Equatable {
        case downloading
        /// The policy is Wi-Fi only and the device isn't on Wi-Fi. Retried on
        /// every sweep, so it starts once Wi-Fi is back and something syncs.
        case waitingForWiFi
        case failed(String)
    }

    private(set) var activity: [MessageID: Activity] = [:]

    /// The room on disk, as last measured plus what was installed since
    /// (#71), so the detail can say why a file waits without walking the
    /// folder on every draw. Room for anything until it's first measured,
    /// which is before anything downloads by itself.
    private(set) var storage = AttachmentStorage.unlimited

    /// Nil when the App Group container couldn't be found. Nothing downloads
    /// then, and every attachment offers its link instead.
    let files: AttachmentFiles?

    private let messages: any MessageStore
    private let subscriptions: any SubscriptionStore
    private let credentials: any NtfyCredentialStoring
    private let fetcher: any AttachmentFetching
    private let temporaryFiles: AttachmentTemporaryFiles
    /// When this was made, by the device's clock. Nothing downloads before
    /// that, so an older temporary file is a dead process's (#101).
    private let createdAt = Date.now
    private let preferences: @MainActor () -> AttachmentPreferences
    /// Retention (#11), so a file the attachment setting removed isn't
    /// downloaded again by the next sweep.
    private let retention: @MainActor () -> RetentionRules
    private let now: @MainActor () -> Date
    /// Stands in for `AttachmentFiles.measureStorage()` in tests, which
    /// can't fill 5 GB or a volume to check the limits (#71).
    private let measureStorageOverride: (@MainActor () async -> AttachmentStorage)?
    /// Called after a download is recorded, so the panes reload. Not sync's
    /// closure, which would start another sweep.
    private let didChangeStore: @MainActor () async -> Void

    /// The last deletion started. Each waits for the one before it.
    @ObservationIgnored private var removal: Task<Void, Never>?
    /// Each server's sweep. A task takes itself out as its last step.
    @ObservationIgnored private var sweeps: [UUID: Task<Void, Never>] = [:]
    /// Servers whose sweep goes round once more.
    @ObservationIgnored private var needsAnotherSweep: Set<UUID> = []
    /// Measures the disk and starts the sweeps. Local work only, so it's never
    /// held up by a server.
    @ObservationIgnored private var starter: CoalescedReload?
    /// The most each automatic download under way may still write. Servers
    /// download at the same time (#114), and without this each would count on
    /// the same free space.
    @ObservationIgnored private var reservations: [MessageID: Int64] = [:]
    /// Servers with a file that fits once a reservation is given back.
    @ObservationIgnored private var waitingForRoom: Set<UUID> = []
    /// Messages whose automatic download failed this launch. Without it, a
    /// file the server answers 500 for would be fetched again after every
    /// message on every topic. A tap on Try Again still fetches it.
    private var failedAutomatically: Set<MessageID> = []
    /// Every download runs in its server's lane (#114).
    private let lanes: ServerLanes
    /// How long an automatic download of up to `maxBytes` may take. A
    /// parameter so tests can use a short one.
    private let automaticDeadline: @Sendable (Int64) -> Duration
    /// Bumped by every install, so the orphan sweep can tell a file that
    /// arrived while it was reading the store's paths.
    private var installCount = 0
    /// What this process has installed since it started, by topic.
    private var installedBytes: [UUID: Int64] = [:]
    /// Drops what's remembered about messages that have gone (#126).
    @ObservationIgnored private var forgetter: CoalescedReload?

    init(
        messages: any MessageStore,
        subscriptions: any SubscriptionStore,
        credentials: any NtfyCredentialStoring,
        files: AttachmentFiles?,
        fetcher: any AttachmentFetching,
        temporaryFiles: AttachmentTemporaryFiles = AttachmentTemporaryFiles(),
        preferences: @escaping @MainActor () -> AttachmentPreferences,
        retention: @escaping @MainActor () -> RetentionRules = { RetentionRules() },
        now: @escaping @MainActor () -> Date = { .now },
        measureStorage: (@MainActor () async -> AttachmentStorage)? = nil,
        automaticDeadline: @escaping @Sendable (Int64) -> Duration = AttachmentDownloader.automaticDeadline(maxBytes:),
        lanes: ServerLanes = ServerLanes(),
        didChangeStore: @escaping @MainActor () async -> Void = {}
    ) {
        self.messages = messages
        self.subscriptions = subscriptions
        self.credentials = credentials
        self.files = files
        self.fetcher = fetcher
        self.temporaryFiles = temporaryFiles
        self.preferences = preferences
        self.retention = retention
        self.now = now
        self.measureStorageOverride = measureStorage
        self.automaticDeadline = automaticDeadline
        self.lanes = lanes
        self.didChangeStore = didChangeStore
        self.starter = CoalescedReload { [weak self] in await self?.startSweeps() }
        self.forgetter = CoalescedReload { [weak self] in await self?.forgetGoneMessages() }
    }

    // MARK: - Queries

    /// The downloaded file, when it's on disk.
    func localFile(for attachment: AttachmentSnapshot) -> URL? {
        files?.existingFile(for: attachment.localPath)
    }

    /// What the detail view shows for a message's attachment.
    func state(for message: MessageSnapshot, server: ServerSnapshot?) -> AttachmentState {
        guard let attachment = message.attachment else { return .expired }
        let local = localFile(for: attachment)
        let decision: AttachmentDecision
        if let url = URL(string: attachment.url), let server {
            decision = AttachmentPolicy.decide(
                attachment,
                hasLocalCopy: local != nil,
                origin: AttachmentOrigin.of(url, serverAddresses: server.serverAddresses),
                preferences: preferences(),
                topic: message.subscriptionID,
                storage: storage,
                now: now(),
                isAgedOut: isAgedOut(message)
            )
        } else {
            decision = .skip(.expired)
        }
        return AttachmentState.resolve(
            localFile: local,
            activity: activity[message.id],
            isExpired: AttachmentPolicy.isExpired(attachment, now: now()),
            decision: decision,
            canDownload: files != nil,
            isAgedOut: isAgedOut(message)
        )
    }

    // MARK: - Downloading

    /// Downloads every attachment the policy allows, and returns when every
    /// server's sweep is done. A call while a sweep is running asks that sweep
    /// to go round once more instead of starting a second one, because sync
    /// calls this after every write and a live stream can write several times
    /// a second.
    ///
    /// Cancelling the caller cancels the sweeps (#33). Background refresh
    /// awaits this, and when iOS ends the task the downloads under way stop
    /// with a `CancellationError`, which leaves the files queued. Without
    /// that, the app is suspended mid-download, the request fails as a
    /// network error, and the file counts as failed until the next launch.
    func downloadPending() async {
        await starter?()
        // Until none is left: a sweep that ended because the disk was
        // reserved starts again when the room is given back, and iOS would
        // suspend the app in the middle of that download.
        while !sweeps.isEmpty {
            let running = Array(sweeps.values)
            await withTaskCancellationHandler {
                for sweep in running { await sweep.value }
            } onCancel: {
                for sweep in running { sweep.cancel() }
            }
        }
    }

    /// `downloadPending()` for a caller that doesn't wait for the files:
    /// starts the sweeps, or asks the running ones to go round once more, and
    /// returns at once (#70, X-ed0ad5db3f).
    ///
    /// Sync and the extension's signal call this after every write. They
    /// used to start a task apiece that awaited the running sweep, and a
    /// server can keep a sweep running for as long as it likes (trickled
    /// bytes, new attachments that send it round again), so a live stream
    /// left one suspended task per message until jetsam. Background refresh
    /// still awaits `downloadPending()`, because it has to (#33).
    func requestSweep() {
        starter?.request()
    }

    private func startSweeps() async {
        // An update takes a message's row without a removal to say so.
        await forgetGoneMessages()
        guard files != nil,
              let servers = try? await subscriptions.servers(),
              let all = try? await subscriptions.subscriptions() else { return }
        // Measured here, then counted up as files land, rather than walking
        // the folder for every file (#71). One installed during the walk may
        // be counted twice until the next. The extension writes beside this
        // without telling it, so this can overshoot by what the extension kept
        // meanwhile, at most 5 MB a push.
        let before = installedBytes
        var measured = await measureStorage()
        for (topic, bytes) in installedBytes {
            measured = measured.adding(bytes - (before[topic] ?? 0), topic: topic)
        }
        storage = measured
        for server in servers where all.contains(where: { $0.serverID == server.id }) {
            startOrExtendSweep(server.id)
        }
    }

    /// Starts a server's sweep, or marks the running one to go round again.
    /// The task takes itself out in the same step as its last check of
    /// `needsAnotherSweep`, so a request can't land between the two and be
    /// lost.
    private func startOrExtendSweep(_ serverID: UUID) {
        guard sweeps[serverID] == nil else {
            needsAnotherSweep.insert(serverID)
            return
        }
        sweeps[serverID] = Task {
            repeat {
                needsAnotherSweep.remove(serverID)
                await sweep(serverID)
            } while needsAnotherSweep.contains(serverID) && !Task.isCancelled
            needsAnotherSweep.remove(serverID)
            sweeps[serverID] = nil
        }
    }

    /// The reader changed the policy or the size limit. Earlier failures may
    /// not be failures any more (a file over the old limit), so they get
    /// another go.
    func preferencesDidChange() async {
        failedAutomatically.removeAll()
        for (id, value) in activity where value != .downloading {
            activity[id] = nil
        }
        await downloadPending()
    }

    /// A tap on Download or Try Again. Ignores the policy, the size cap and
    /// the external-host rule, because the reader chose this file. It still
    /// stops a little past the declared size, or at 1 GB (#48).
    func download(_ id: MessageID) async {
        guard activity[id] != .downloading,
              let message = (try? await messages.message(id: id)).flatMap(PendingAttachment.init),
              let subscription = try? await subscriptions.subscription(id: id.subscriptionID),
              let server = try? await subscriptions.server(id: subscription.serverID) else { return }
        _ = await attempt(message, server: server, isUserInitiated: true)
    }

    /// The longest an automatic download may take (#81, F-ba47405925): a
    /// minute, plus `maxBytes` at 256 KB/s (about 2 Mbit/s), never past the
    /// session's 30 minutes. A trickled file holds up its server's others,
    /// and the room reserved for it. A tap keeps the full half hour: the
    /// reader is waiting for that file.
    nonisolated static func automaticDeadline(maxBytes: Int64) -> Duration {
        let seconds = 60 + max(0, maxBytes) / (256 * 1024)
        // network-rule: maxBytes is the reader's size limit or the disk room (AttachmentPolicy), never a server's number, and the result is capped at 30 minutes.
        return .seconds(min(seconds, 30 * 60))
    }

    /// Rows the sweep reads from the store at a time (#82).
    nonisolated static let sweepPageSize = 500

    /// Goes through one server's queue once, newest first.
    private func sweep(_ serverID: UUID) async {
        guard let server = try? await subscriptions.server(id: serverID),
              let all = try? await subscriptions.subscriptions() else { return }
        let topics = Set(all.filter { $0.serverID == serverID }.map(\.id))
        // In pages (#82, F-b2f2aafcc4): external links stay in the queue for
        // good, so reading it whole held every one of them in memory on every
        // pass.
        var offset = 0
        while true {
            if Task.isCancelled { return }
            guard let page = try? await messages.messagesAwaitingAttachment(
                in: topics, now: now(), offset: offset, limit: Self.sweepPageSize
            ) else { return }
            var recorded = 0
            for pending in page.items {
                if Task.isCancelled || lanes.isClosed(serverID) { return }
                guard !failedAutomatically.contains(pending.id), activity[pending.id] != .downloading else { continue }
                if await attempt(pending, server: server, isUserInitiated: false) { recorded += 1 }
            }
            guard page.fetched == Self.sweepPageSize else { return }
            // A recorded file takes its row out of the queue, so the rows
            // after it move up. Other changes in the meantime (a delete, the
            // extension's download) can make a page skip a row; the next pass
            // takes it.
            offset += page.fetched - recorded
        }
    }

    /// What the policy says about a file nobody tapped, with the room other
    /// downloads have reserved taken off.
    ///
    /// Nil when only those reservations are in the way: it's not a reason to
    /// show the reader, and lowering the file's cap to what they leave would
    /// fail one with no declared size for good. `releaseRoom` starts the
    /// server's sweep again.
    private func automaticDecision(
        serverID: UUID, _ decide: (AttachmentStorage) -> AttachmentDecision
    ) -> AttachmentDecision? {
        let decision = decide(storage)
        guard !reservations.isEmpty, case .download = decision else { return decision }
        // `adding` stops at the largest number instead of overflowing. Each
        // counts towards its own topic's share too (#126).
        let afterOthers = reservations.reduce(storage) { $0.adding($1.value, topic: $1.key.subscriptionID) }
        if decide(afterOthers) == decision { return decision }
        waitingForRoom.insert(serverID)
        return nil
    }

    /// Gives back a download's reservation. Unless nothing was tried (no
    /// Wi-Fi, a cancelled sweep), servers waiting for the room look again:
    /// two that keep failing to start would otherwise wake each other forever.
    private func releaseRoom(_ id: MessageID, wakesOthers: Bool) {
        guard reservations.removeValue(forKey: id) != nil, wakesOthers else { return }
        let waiting = waitingForRoom
        waitingForRoom = []
        for serverID in waiting where !lanes.isClosed(serverID) { startOrExtendSweep(serverID) }
    }

    /// Downloads one file if the policy allows. True if it's now recorded.
    private func attempt(
        _ message: PendingAttachment,
        server: ServerSnapshot,
        isUserInitiated: Bool
    ) async -> Bool {
        guard let files,
              let url = URL(string: message.attachment.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let attachment = message.attachment
        let origin = AttachmentOrigin.of(url, serverAddresses: server.serverAddresses)
        let decide = { (storage: AttachmentStorage) in
            AttachmentPolicy.decide(
                attachment,
                hasLocalCopy: files.existingFile(for: attachment.localPath) != nil,
                origin: origin,
                preferences: self.preferences(),
                topic: message.id.subscriptionID,
                storage: storage,
                now: self.now(),
                isUserInitiated: isUserInitiated,
                isAgedOut: self.isAgedOut(time: message.time, isRead: message.isRead)
            )
        }
        let decision = isUserInitiated ? decide(storage) : automaticDecision(serverID: server.id, decide)
        guard case .download(let allowsExpensiveNetwork, let maxBytes)? = decision else { return false }
        let id = message.id
        var wakesOthers = true
        // In the same step as the decision, so no other server can decide on
        // this room in between.
        if !isUserInitiated { reservations[id] = maxBytes }
        defer { if !isUserInitiated { releaseRoom(id, wakesOthers: wakesOthers) } }

        // The sweep read its page of rows before the downloads ahead of this
        // one. The reader may have deleted the message since (#103,
        // X-181d17e236), or the extension fetched the file. After the policy,
        // so the external links it skips don't each cost a read. A removed
        // topic or server closes the lane instead.
        if !isUserInitiated {
            guard let current = try? await messages.message(id: id),
                  current.attachment?.url == attachment.url,
                  current.attachment?.localPath == nil,
                  activity[id] != .downloading else { return false }
        }

        // The reader's credentials go to their own server and nowhere else.
        var stored: NtfyCredentials?
        if origin == .server, server.authKind != .none, let address = try? NtfyServerURL(server.baseURL) {
            stored = (try? credentials.load(for: address)) ?? nil
        }

        let deadline = automaticDeadline(maxBytes)
        activity[id] = .downloading
        // Every way out deletes it (#101): a failed install, a cancelled
        // sweep, and a fetch that finishes just as its deadline passes, whose
        // result `withDeadline` drops. It waits for the fetch to end first,
        // so nothing writes the file after this. Once installed, it's gone.
        let temporary = temporaryFiles.newFile()
        defer { temporaryFiles.remove(temporary) }
        do {
            // Only the reader's tap may end on another host (#50): the sweep
            // chose this file for its origin, so a redirect can't move it.
            let fetcher = self.fetcher
            let fetch: @Sendable () async throws -> Void = { [stored] in
                try await fetcher.fetch(
                    url,
                    credentials: stored,
                    followsRedirectsOffOrigin: isUserInitiated && stored == nil,
                    allowsExpensiveNetwork: allowsExpensiveNetwork,
                    maxBytes: maxBytes,
                    to: temporary
                )
            }
            try await lanes.run(server.id, topic: id.subscriptionID) {
                if isUserInitiated {
                    try await fetch()
                } else {
                    try await withDeadline(deadline, operation: fetch)
                }
            }
            let path = AttachmentFiles.relativePath(for: id, name: attachment.name.text, type: attachment.type)
            // A removal still running may name this path: the file this one
            // replaces, or one retention took before the reader tapped.
            await finishRemovals()
            let installed = try files.install(temporary, at: path)
            installCount += 1
            // Counted before anything else can run, so the next decision
            // sees it even though the reservation is about to go.
            let kept = AttachmentFiles.allocatedSize(ofFile: installed)
            installedBytes[id.subscriptionID, default: 0] += kept
            storage = storage.adding(kept, topic: id.subscriptionID)
            let recorded = try await messages.setAttachmentLocalPath(path, id: id, attachmentURL: attachment.url)
            if !recorded {
                // Deleted, or given a different attachment, while this ran.
                files.remove([path])
            }
            activity[id] = nil
            failedAutomatically.remove(id)
            await didChangeStore()
            return recorded
        } catch AttachmentFetchError.waitingForWiFi {
            activity[id] = .waitingForWiFi
            wakesOthers = false
            await forgetIfGone(id)
        } catch is CancellationError {
            // iOS ended the refresh, or the reader removed the topic.
            activity[id] = nil
            if Task.isCancelled { wakesOthers = false }
        } catch let error as URLError where error.code == .timedOut && !isUserInitiated {
            // Only `withDeadline` throws a bare `URLError`: the fetcher
            // translates its own.
            failedAutomatically.insert(id)
            activity[id] = .failed(Self.tooSlowDescription)
            await forgetIfGone(id)
        } catch {
            if !isUserInitiated { failedAutomatically.insert(id) }
            activity[id] = .failed(Self.describe(error, isUserInitiated: isUserInitiated))
            await forgetIfGone(id)
        }
        return false
    }

    // MARK: - Forgetting

    /// How many messages something is remembered about, for tests.
    var rememberedCount: Int { failedAutomatically.union(activity.keys).count }

    /// Returns once nothing is remembered about a message that's gone.
    func finishForgetting() async {
        await forgetter?()
    }

    /// Drops the failure and the status of every message that's no longer in
    /// the store, whatever took it (#126, F-f163a69a70): a server answering 404
    /// for each new message's file grew both for as long as the app ran.
    ///
    /// Asks the store what's left instead of being told what went, so a new
    /// way of deleting rows can't be left out. A message still there keeps
    /// its failure, so its file isn't fetched again after every write.
    private func forgetGoneMessages() async {
        let remembered = failedAutomatically.union(activity.keys).filter { activity[$0] != .downloading }
        guard !remembered.isEmpty,
              let existing = try? await messages.existingMessageIDs(Array(remembered)) else { return }
        for id in remembered.subtracting(existing) where activity[id] != .downloading {
            failedAutomatically.remove(id)
            activity[id] = nil
        }
    }

    /// For a download that ends after its message went, when the removal has
    /// been and gone.
    private func forgetIfGone(_ id: MessageID) async {
        guard let existing = try? await messages.existingMessageIDs([id]), existing.isEmpty,
              activity[id] != .downloading else { return }
        failedAutomatically.remove(id)
        activity[id] = nil
    }

    /// An automatic download that ran past its deadline (#81). A tap has
    /// longer, so it may still get the file.
    nonisolated static let tooSlowDescription = "The server sent it too slowly to download by itself."

    // MARK: - Removing

    /// Deletes the files a delete or prune orphaned. Every caller that gets a
    /// `RemovalResult` from the store passes it here: sync's `message_delete`,
    /// an update that replaced a file (#101), unsubscribing, removing a server, and retention (#11).
    ///
    /// Returns before they're gone (#105, X-ff67ee3148): a trim after a flood
    /// can name thousands, and deleting them here froze the app. What a killed
    /// process didn't get to goes in the next launch's sweep.
    func removeFiles(_ result: RemovalResult) {
        if !failedAutomatically.isEmpty || !activity.isEmpty { forgetter?.request() }
        guard let files, !result.attachmentLocalPaths.isEmpty else { return }
        let previous = removal
        removal = Task {
            await previous?.value
            await files.removeOffMain(result.attachmentLocalPaths)
        }
    }

    /// Returns once every file handed to `removeFiles` so far is gone.
    func finishRemovals() async {
        await removal?.value
    }

    /// Deletes files no message points to, the temporary files an earlier run
    /// was killed before deleting (#101), and lets the queue take again
    /// any row whose file is missing. Run once at launch, before the first
    /// sweep.
    ///
    /// Skipped if a download is running or finished while the store's paths
    /// were being read, since its file could be on disk before its path is
    /// recorded. The next launch catches anything this skips.
    ///
    /// The extension's downloads don't go through `installCount` (#82,
    /// X-1eaebd1f08): it installs a file, then records it, in its own
    /// process, so a file could land after the paths were read and be
    /// deleted while its row kept the path. A file installed less than
    /// `orphanGrace` before this started is left for the next launch, which
    /// covers the extension's whole run. And a row whose file is missing has
    /// its path cleared, so the queue (path is nil) fetches it again while
    /// the server still has it, instead of it saying Expired by morning.
    func removeOrphans() async {
        temporaryFiles.removeLeftovers(before: createdAt)
        guard let files else { return }
        // The device's clock, not `now`: file dates are on it.
        let cutoff = Date.now.addingTimeInterval(-Self.orphanGrace)
        let before = installCount
        guard let kept = try? await messages.attachmentLocalPaths(),
              installCount == before,
              !activity.values.contains(.downloading) else { return }
        let missing = await files.sweepOrphans(keeping: kept, installedBefore: cutoff)
        // A tap can install a file during the walk, at a path it found missing.
        guard installCount == before else { return }
        try? await messages.clearAttachmentLocalPaths(missing)
    }

    /// How recent a file the orphan sweep leaves alone (#82): longer than
    /// the extension lives, about 30 seconds, between installing a file and
    /// recording it.
    nonisolated static let orphanGrace: TimeInterval = 5 * 60

    // MARK: - Helpers

    private func measureStorage() async -> AttachmentStorage {
        if let measureStorageOverride { return await measureStorageOverride() }
        return await files?.measureStorage() ?? .unlimited
    }

    private func isAgedOut(_ message: MessageSnapshot) -> Bool {
        isAgedOut(time: message.time, isRead: message.isRead)
    }

    private func isAgedOut(time: Date, isRead: Bool) -> Bool {
        retention().attachmentHasAgedOut(messageTime: time, isRead: isRead, now: now())
    }

    /// - Parameter isUserInitiated: a tap ignores the reader's limit, so a
    ///   tapped file that's too large hit the declared size or the ceiling
    ///   instead (#48).
    nonisolated static func describe(_ error: any Error, isUserInitiated: Bool = false) -> String {
        switch error as? AttachmentFetchError {
        case .overSizeLimit where isUserInitiated: "It's larger than the message said, or over Pondping's 1 GB limit."
        // The limit is the reader's, or the room left on disk (#71), which
        // lowers the cap for a file with no size or a lying one.
        case .overSizeLimit: "It's larger than your download limit, or than the room left for attachments."
        case .waitingForWiFi: "Waiting for Wi-Fi."
        case .gone: "The server no longer has this file."
        case .httpFailure(let status): "The server answered \(status)."
        case .redirectRefused: "The server redirected to another host, which Pondping doesn't follow with your sign-in or without a tap."
        case .offline: "Downloads are off in this test run."
        case .transport(let description): description
        case nil: error.localizedDescription
        }
    }
}

/// What the detail view shows for one attachment.
nonisolated enum AttachmentState: Sendable, Equatable {
    /// Downloaded. Shown from the local copy whatever the server's expiry
    /// says: this is what #10 is for.
    case local(URL)
    case downloading
    case waitingForWiFi
    /// On the server and not downloaded. The reason says why it didn't
    /// download by itself. Nil means it's queued and should start soon.
    case available(AttachmentSkipReason?)
    case failed(String)
    /// No local copy, and the server's copy has expired. The only state that
    /// says "Expired".
    case expired
    /// Removed by the attachment retention setting (#11), and the server's
    /// copy has expired too, so there's nothing to offer. Separate from
    /// `expired`, which says the file was never downloaded.
    case removed

    /// Pure, so the precedence is tested without a downloader.
    static func resolve(
        localFile: URL?,
        activity: AttachmentDownloader.Activity?,
        isExpired: Bool,
        decision: AttachmentDecision,
        canDownload: Bool,
        isAgedOut: Bool = false
    ) -> AttachmentState {
        if let localFile { return .local(localFile) }
        if activity == .downloading { return .downloading }
        if isExpired { return isAgedOut ? .removed : .expired }
        guard canDownload else { return .failed("Pondping couldn't find its storage folder.") }
        switch activity {
        case .failed(let message): return .failed(message)
        case .waitingForWiFi: return .waitingForWiFi
        case .downloading, nil: break
        }
        switch decision {
        case .skip(.expired): return .expired
        case .skip(let reason): return .available(reason)
        case .download: return .available(nil)
        }
    }
}
