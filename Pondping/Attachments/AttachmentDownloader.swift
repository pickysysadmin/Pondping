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
/// **Every write goes through one queue.** Sync calls `requestSweep()`
/// after it writes messages, and the queue is whatever
/// `messagesAwaitingAttachment` returns, so a catch-up, the live stream, a
/// policy change and a relaunch after a failed download all take the same
/// path. Downloads run one at a time, newest message first, as Pondscroll's
/// `FaviconLoader` does: there's no hurry, and one at a time keeps a phone's
/// first sync of a busy topic from opening dozens of connections.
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

    /// The room on disk as the last sweep measured it (#71), so the detail
    /// can say why a file waits without walking the folder on every draw.
    /// Room for anything until the first sweep measures it.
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
    private var sweepTask: Task<Void, Never>?
    private var needsAnotherSweep = false
    /// Messages whose automatic download failed this launch. Without it, a
    /// file the server answers 500 for would be fetched again after every
    /// message on every topic. A tap on Try Again still fetches it.
    private var failedAutomatically: Set<MessageID> = []
    /// Knows whose automatic downloads were slow. The sweep takes their
    /// files after everyone else's, so a server that trickles its files holds
    /// up other servers' downloads no more than once (#81).
    private let serverTime: ServerTime
    /// How long one server's downloads may take before the others get a turn
    /// (#103). A parameter so tests can use a short one.
    private let serverBudget: Duration
    /// The same while iOS's background time is running, and the longest one
    /// file may take then.
    private let shortDeadline: Duration
    @ObservationIgnored private let clock = ContinuousClock()
    /// How long an automatic download of up to `maxBytes` may take. A
    /// parameter so tests can use a short one.
    private let automaticDeadline: @Sendable (Int64) -> Duration
    /// Bumped by every install, so the orphan sweep can tell a file that
    /// arrived while it was reading the store's paths.
    private var installCount = 0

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
        serverTime: ServerTime = ServerTime(),
        serverBudget: Duration = AttachmentDownloader.serverBudget,
        shortDeadline: Duration = AttachmentDownloader.shortDeadline,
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
        self.serverTime = serverTime
        self.serverBudget = serverBudget
        self.shortDeadline = shortDeadline
        self.didChangeStore = didChangeStore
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

    /// Downloads every attachment the policy allows. A call while a sweep is
    /// running asks that sweep to go round once more instead of starting a
    /// second one, because sync calls this after every write and a live
    /// stream can write several times a second.
    ///
    /// Cancelling the caller cancels the sweep (#33). Background refresh
    /// awaits this, and when iOS ends the task the download under way stops
    /// with a `CancellationError`, which leaves the file queued. Without
    /// that, the app is suspended mid-download, the request fails as a
    /// network error, and the file counts as failed until the next launch.
    func downloadPending() async {
        let task = startOrExtendSweep()
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// `downloadPending()` for a caller that doesn't wait for the files:
    /// starts a sweep, or asks the running one to go round once more, and
    /// returns at once (#70, X-ed0ad5db3f).
    ///
    /// Sync and the extension's signal call this after every write. They
    /// used to start a task apiece that awaited the running sweep, and a
    /// server can keep a sweep running for as long as it likes (trickled
    /// bytes, new attachments that send it round again), so a live stream
    /// left one suspended task per message until jetsam. Background refresh
    /// still awaits `downloadPending()`, because it has to (#33).
    func requestSweep() {
        _ = startOrExtendSweep()
    }

    /// The running sweep, marked to go round again, or a new one. The task
    /// clears `sweepTask` itself, in the same step as its last check of
    /// `needsAnotherSweep`, so a request can't land between the two and be
    /// lost.
    private func startOrExtendSweep() -> Task<Void, Never> {
        if let sweepTask {
            needsAnotherSweep = true
            return sweepTask
        }
        let task = Task {
            await sweep()
            sweepTask = nil
        }
        sweepTask = task
        return task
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
        await attempt(message, server: server, storage: storage, isUserInitiated: true)
    }

    /// The longest an automatic download may take (#81, F-ba47405925): a
    /// minute, plus `maxBytes` at 256 KB/s (about 2 Mbit/s), never past the
    /// session's 30 minutes. The sweep downloads one file at a time, so with
    /// only the session's limit, a server trickling its files held every
    /// other server's for half an hour a file. A tap keeps the full half
    /// hour: the reader is waiting for that file.
    nonisolated static func automaticDeadline(maxBytes: Int64) -> Duration {
        let seconds = 60 + max(0, maxBytes) / (256 * 1024)
        // network-rule: maxBytes is the reader's size limit or the disk room (AttachmentPolicy), never a server's number, and the result is capped at 30 minutes.
        return .seconds(min(seconds, 30 * 60))
    }

    nonisolated static let serverBudget: Duration = .seconds(60)
    nonisolated static let shortDeadline: Duration = .seconds(10)

    private enum Outcome {
        /// Downloaded, and this many bytes kept on disk.
        case kept(Int64)
        /// An automatic download ran past `automaticDeadline`.
        case timedOut
        /// It ran past background refresh's short deadline instead. The file
        /// stays queued, and its server gets another turn after the others.
        case cutShort
        /// The sweep was cancelled during it.
        case cancelled
        /// Anything else: skipped, failed, or not kept.
        case none
    }

    /// Rows the sweep reads from the store at a time (#82).
    nonisolated static let sweepPageSize = 500

    private func sweep() async {
        repeat {
            needsAnotherSweep = false
            guard files != nil,
                  let servers = try? await subscriptions.servers(),
                  // `continue` in a repeat-while goes to its condition, so
                  // a request that arrived during these reads still counts.
                  let all = try? await subscriptions.subscriptions() else { continue }
            // Measured once a pass, then counted up as files land, rather
            // than walking the folder for every file (#71). The extension
            // writes beside this without telling it, so a pass can overshoot
            // by what the extension kept meanwhile, at most 5 MB a push.
            let room = await measureStorage()
            storage = room
            let serverByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let serverBySubscription = Dictionary(
                all.compactMap { subscription in serverByID[subscription.serverID].map { (subscription.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            // Slow servers take their turn after everyone else (#81), and
            // one at a time, so each gets a budget of its own (#103).
            let slow = serverTime.slowServers(.attachments)
            var pass = Pass(serverBySubscription: serverBySubscription, slow: Set(slow), room: room)
            var turns: [UUID?] = [nil] + slow
            while !turns.isEmpty {
                let turn = turns.removeFirst()
                let before = turn.map(pass.tally.time) ?? .zero
                turns += await takeTurn(turn, &pass)
                if Task.isCancelled { return }
                // After a slow server's turn, look for new files before the
                // next one's: they'd otherwise wait for all of them.
                if let turn, needsAnotherSweep, ServerTime.isSlow(pass.tally.time(turn) - before, of: serverBudget) {
                    break
                }
            }
            for id in pass.delivered where !pass.timedOut.contains(id)
                && !ServerTime.isSlow(pass.tally.time(id), of: serverBudget) {
                serverTime.clearSlow(id, .attachments)
            }
        } while needsAnotherSweep
    }

    /// What one pass over the queue keeps track of.
    private struct Pass {
        let serverBySubscription: [UUID: ServerSnapshot]
        /// Left out of the first turn. Each has a turn of its own.
        let slow: Set<UUID>
        var room: AttachmentStorage
        /// Out for the rest of the pass, so a server's other files don't each
        /// cost the others a deadline.
        var timedOut: Set<UUID> = []
        /// Servers that a file arrived from.
        var delivered: Set<UUID> = []
        var tally = ServerTally()
    }

    /// Goes through the queue once, newest first, for the slow server `only`,
    /// or with nil for every server that isn't slow. Returns the servers that
    /// need another turn.
    ///
    /// A server's turn ends once it has used `serverBudget`, however its
    /// downloads went (#103, F-ba47405925). Only outlasting a file's deadline
    /// used to count, so a server that stalled or finished just inside it
    /// took minutes a file from the others, whose files can expire meanwhile.
    /// It gets another turn rather than being dropped for the pass, because
    /// an honest server with large files uses its budget too.
    private func takeTurn(_ only: UUID?, _ pass: inout Pass) async -> [UUID] {
        var used = ServerTally()
        var waiting: [UUID] = []
        // In pages (#82, F-b2f2aafcc4): external links stay in the queue for
        // good, so reading it whole held every one of them in memory on every
        // pass.
        var offset = 0
        while true {
            if Task.isCancelled { return waiting }
            guard let page = try? await messages.messagesAwaitingAttachment(
                now: now(), offset: offset, limit: Self.sweepPageSize
            ) else { return waiting }
            var recorded = 0
            for pending in page.items {
                if Task.isCancelled { return waiting }
                guard let server = pass.serverBySubscription[pending.id.subscriptionID],
                      only.map({ $0 == server.id }) ?? !pass.slow.contains(server.id),
                      !waiting.contains(server.id),
                      !pass.timedOut.contains(server.id),
                      !failedAutomatically.contains(pending.id),
                      activity[pending.id] != .downloading else { continue }
                // Short only while others may be waiting. A slow server's
                // turn comes last, so it can have what's left of the time.
                let isShort = serverTime.isShort && only == nil
                let budget = isShort ? min(serverBudget, shortDeadline) : serverBudget
                let started = clock.now
                let outcome = await attempt(
                    pending, server: server, storage: pass.room, isUserInitiated: false,
                    shortDeadline: isShort ? shortDeadline : nil
                )
                let took = clock.now - started
                used.add(took, for: server.id)
                pass.tally.add(took, for: server.id)
                var isSlow = ServerTime.isSlow(pass.tally.time(server.id), of: budget)
                switch outcome {
                case .kept(let kept):
                    recorded += 1
                    pass.room = pass.room.adding(kept)
                    storage = pass.room
                    pass.delivered.insert(server.id)
                case .timedOut:
                    pass.timedOut.insert(server.id)
                    isSlow = true
                case .cutShort:
                    waiting.append(server.id)
                    isSlow = true
                case .cancelled:
                    // iOS's time ran out (#103, X-067dbb9fdc). Its limit is
                    // shorter than a file's deadline, so without this the same
                    // stalled file went first in every background refresh.
                    isSlow = isSlow || pass.tally.usedMost(server.id)
                case .none:
                    // A failure that took this long is a stall: the session's
                    // idle timeout is shorter than most files' deadline.
                    if ServerTime.isSlow(took, of: budget) { pass.timedOut.insert(server.id) }
                }
                if isSlow { serverTime.markSlow(server.id, .attachments) }
                if used.time(server.id) >= budget, !pass.timedOut.contains(server.id), !waiting.contains(server.id) {
                    waiting.append(server.id)
                }
                // Nobody else's files to look for.
                if let only, waiting.contains(only) || pass.timedOut.contains(only) { return waiting }
            }
            guard page.fetched == Self.sweepPageSize else { return waiting }
            // A recorded file takes its row out of the queue, so the rows
            // after it move up. Other changes in the meantime (a delete, the
            // extension's download) can make a page skip a row; the next pass
            // takes it.
            offset += page.fetched - recorded
        }
    }

    /// Downloads one file if the policy allows, and says how it went.
    @discardableResult
    private func attempt(
        _ message: PendingAttachment,
        server: ServerSnapshot,
        storage: AttachmentStorage,
        isUserInitiated: Bool,
        shortDeadline: Duration? = nil
    ) async -> Outcome {
        guard let files,
              let url = URL(string: message.attachment.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return .none }
        let attachment = message.attachment
        let origin = AttachmentOrigin.of(url, serverAddresses: server.serverAddresses)
        let decision = AttachmentPolicy.decide(
            attachment,
            hasLocalCopy: files.existingFile(for: attachment.localPath) != nil,
            origin: origin,
            preferences: preferences(),
            storage: storage,
            now: now(),
            isUserInitiated: isUserInitiated,
            isAgedOut: isAgedOut(time: message.time, isRead: message.isRead)
        )
        guard case .download(let allowsExpensiveNetwork, let maxBytes) = decision else { return .none }

        // The sweep read its page of rows, and its list of servers, before
        // the downloads ahead of this one. The reader may have removed the
        // message, topic or server since (#103, X-181d17e236), or the
        // extension fetched the file. After the policy, so the external links
        // it skips don't each cost a read.
        if !isUserInitiated {
            guard let current = try? await messages.message(id: message.id),
                  current.attachment?.url == attachment.url,
                  current.attachment?.localPath == nil,
                  (try? await subscriptions.isFollowed(message.id.subscriptionID)) == true,
                  activity[message.id] != .downloading else { return .none }
        }

        // The reader's credentials go to their own server and nowhere else.
        var stored: NtfyCredentials?
        if origin == .server, server.authKind != .none, let address = try? NtfyServerURL(server.baseURL) {
            stored = (try? credentials.load(for: address)) ?? nil
        }

        let id = message.id
        let fullDeadline = automaticDeadline(maxBytes)
        let deadline = min(fullDeadline, shortDeadline ?? fullDeadline)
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
            if isUserInitiated {
                try await fetch()
            } else {
                try await withDeadline(deadline, operation: fetch)
            }
            let path = AttachmentFiles.relativePath(for: id, name: attachment.name, type: attachment.type)
            // A removal still running may name this path: the file this one
            // replaces, or one retention took before the reader tapped.
            await finishRemovals()
            let installed = try files.install(temporary, at: path)
            installCount += 1
            let kept = AttachmentFiles.allocatedSize(ofFile: installed)
            let recorded = try await messages.setAttachmentLocalPath(path, id: id, attachmentURL: attachment.url)
            if !recorded {
                // Deleted, or given a different attachment, while this ran.
                files.remove([path])
            }
            activity[id] = nil
            failedAutomatically.remove(id)
            await didChangeStore()
            return recorded ? .kept(kept) : .none
        } catch AttachmentFetchError.waitingForWiFi {
            activity[id] = .waitingForWiFi
        } catch is CancellationError {
            activity[id] = nil
            if Task.isCancelled { return .cancelled }
        } catch let error as URLError where error.code == .timedOut && !isUserInitiated {
            // Only `withDeadline` throws a bare `URLError`: the fetcher
            // translates its own.
            if deadline < fullDeadline {
                activity[id] = nil
                return .cutShort
            }
            failedAutomatically.insert(id)
            activity[id] = .failed(Self.tooSlowDescription)
            return .timedOut
        } catch {
            if !isUserInitiated { failedAutomatically.insert(id) }
            activity[id] = .failed(Self.describe(error, isUserInitiated: isUserInitiated))
        }
        return .none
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
