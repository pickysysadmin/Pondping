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
/// **Forgetting means quieter (#119).** A list has to drop entries, and a
/// message it had dropped used to count as new, so each way of forgetting was
/// a way to sound again. So each topic also keeps the time it has forgotten
/// through. A message at or before it that isn't on the list may have alerted
/// or been read already, and is never critical.
///
/// One file for each topic, not one list: other topics can't push an entry
/// out, and the extension reads only the topic it was woken for. Named by
/// `topicKey`, not the subscription's id, so adding a topic again finds it.
/// Files rather than the App Group defaults, because each is replaced whole
/// under a lock that both processes take, and old ones can be listed.
///
/// Not columns in the store: being stored isn't being alerted (the live stream
/// often stores a message before its push arrives), and the record has to
/// outlive the rows and the topic.
///
/// Shared with the Notification Service Extension, which claims. The app's
/// store writes what it forgets.
nonisolated struct AlertedMessages: Sendable {

    enum Claim: Sendable, Equatable {
        /// Recorded now: it may sound, and be critical.
        case first
        /// It has alerted before: silent, never critical.
        case repeated
        /// Not on the list, but from the time the record no longer covers. It
        /// sounds as its priority says, because it could be a real message
        /// that arrived very late, but it's never critical (#119).
        case forgotten
        /// The record couldn't be read or written. As for `forgotten`: losing
        /// an alert is worse than repeating one, and any doubt means not
        /// critical.
        case unknown
    }

    /// When a message was sent, as the store has it. `time` is limited to
    /// this device's clock (#116), so a server can't push a topic's
    /// forgotten-through time into the future.
    struct Sent: Sendable, Equatable {
        var time: Date
        /// The server's own time, when `time` had to be limited.
        var originalTime: Date?
    }

    /// Each topic's newest entries. Past this the oldest go, and the
    /// forgotten-through time moves up to them. About 60 KB, which the
    /// extension can afford.
    static let limit = 1_000

    /// How long a removed topic's record is kept (Eric, #119).
    static let keptAfterRemoval: TimeInterval = 30 * 86_400

    static let folderName = "AlertRecord"

    /// How long to wait for the other process. The lock is only held for one
    /// small read and write, never across an `await`.
    private static let lockWait: Duration = .seconds(1)

    let directory: URL
    private let now: @Sendable () -> Date

    init(directory: URL, now: @escaping @Sendable () -> Date = { .now }) {
        self.directory = directory
        self.now = now
    }

    /// In the App Group container, or nil when the entitlement is missing.
    static func appGroup() -> AlertedMessages? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: PondpingSchema.appGroupIdentifier)
            .map { AlertedMessages(directory: $0.appending(path: folderName, directoryHint: .isDirectory)) }
    }

    /// Names a topic's record: a hash, because it outlives the topic.
    ///
    /// Not the hash the relay uses. That one follows the server's reported
    /// `base_url`, so a server changing its spelling (`:443`, a slash) would
    /// start an empty record. The origin has one spelling.
    static func topicKey(server: NtfyServerURL, topic: String) -> String {
        NtfyTopicHash.hash(baseURL: server.originString, topic: topic)
    }

    // MARK: - The extension

    func contains(_ ntfyID: String, topic key: String) -> Bool {
        // No lock: a record is replaced whole.
        ((try? read(key)) ?? nil)?.entries.contains { $0.id == ntfyID } ?? false
    }

    /// Records the message as alerted, and says whether it may be the first
    /// time.
    func claim(_ ntfyID: String, sent: Sent, topic key: String) -> Claim {
        locked {
            var record = try read(key) ?? Record()
            if record.entries.contains(where: { $0.id == ntfyID }) { return .repeated }
            let isForgotten = record.hasForgotten(sent, now: now())
            record.entries.append(Entry(id: ntfyID, time: sent.time, originalTime: sent.originalTime))
            while record.entries.count > Self.limit { record.forget(record.entries.removeFirst().sent) }
            record.removedAt = nil
            try write(record, key)
            return isForgotten ? .forgotten : .first
        } ?? .unknown
    }

    /// Records that a push for this message is about to get its attachment,
    /// and says whether it's the first (#126, X-f55c727aee).
    ///
    /// A list of its own, not `entries`: a muted or low-priority message never
    /// alerts, and its pushes replay just as well. It changes nothing about
    /// how anything sounds. Cut to `limit` like `entries`, with no
    /// forgotten-through time, since forgetting one costs one more download.
    /// True when the record can't be read or written: an extra download is
    /// better than a file that's lost.
    func claimAttachment(_ ntfyID: String, topic key: String) -> Bool {
        locked {
            var record = try read(key) ?? Record()
            var tried = record.attachments ?? []
            if tried.contains(ntfyID) { return false }
            tried.append(ntfyID)
            record.attachments = Array(tried.suffix(Self.limit))
            record.removedAt = nil
            try write(record, key)
            return true
        } ?? true
    }

    // MARK: - The app's store

    /// Call before losing what's known about messages (that they were read,
    /// or alerted) up to `sent`: before, so nothing is gone unrecorded if the
    /// app stops in between.
    ///
    /// - Parameter isRemoved: the reader removed the topic, which starts
    ///   `keptAfterRemoval`.
    /// - Returns: false when it couldn't be recorded.
    func forget(through sent: Sent?, topic key: String, isRemoved: Bool = false) -> Bool {
        locked {
            let stored = try read(key)
            guard stored != nil || sent != nil else { return true }
            var record = stored ?? Record()
            if let sent { record.forget(sent) }
            if isRemoved { record.removedAt = now() }
            if record != stored { try write(record, key) }
            return true
        } ?? false
    }

    /// Deletes the records of topics removed over `keptAfterRemoval` ago.
    ///
    /// - Parameter followed: the topics' keys now. A topic added again
    ///   mustn't lose its record 30 days after it was once removed, and one
    ///   whose removal couldn't be recorded starts its 30 days here.
    func removeExpired(followed: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else { return }
        let keys = names.filter { $0.hasSuffix(Self.fileSuffix) }.map { String($0.dropLast(Self.fileSuffix.count)) }
        _ = locked {
            // One that fails is left for the next prune.
            for key in keys { try? expire(key, isFollowed: followed.contains(key)) }
        }
    }

    private func expire(_ key: String, isFollowed: Bool) throws {
        guard var record = try read(key) else { return }
        let now = now()
        if isFollowed {
            guard record.removedAt != nil else { return }
            record.removedAt = nil
        } else if let removedAt = record.removedAt, removedAt <= now {
            guard now.timeIntervalSince(removedAt) > Self.keptAfterRemoval else { return }
            return try FileManager.default.removeItem(at: file(key))
        } else {
            // Not dated yet, or dated by a clock that has since been put right.
            record.removedAt = now
        }
        try write(record, key)
    }

    // MARK: - The file

    private struct Entry: Codable, Equatable {
        let id: String
        let time: Date
        let originalTime: Date?

        var sent: Sent { Sent(time: time, originalTime: originalTime) }
    }

    private struct Record: Codable, Equatable {
        /// Oldest first, by when each alerted.
        var entries: [Entry] = []
        var forgottenThrough: Date?
        /// The same for messages from the future, by the server's own time.
        /// Delivered again, one gets a later limited time than it had, and
        /// would pass for new.
        var forgottenFutureThrough: Date?
        /// When the topic was removed. Nil while it's followed.
        var removedAt: Date?
        /// Messages whose attachment a push has tried, oldest first (#126).
        /// Optional, so a record from before it still decodes.
        var attachments: [String]?

        mutating func forget(_ sent: Sent) {
            forgottenThrough = max(forgottenThrough ?? .distantPast, sent.time)
            if let originalTime = sent.originalTime {
                forgottenFutureThrough = max(forgottenFutureThrough ?? .distantPast, originalTime)
            }
        }

        func hasForgotten(_ sent: Sent, now: Date) -> Bool {
            let through = forgottenThrough ?? .distantPast
            let future = forgottenFutureThrough ?? .distantPast
            // By the server's own time, so on a device whose clock is slow,
            // where every message is from the future, a new one is still new.
            if let originalTime = sent.originalTime { return originalTime <= max(through, future) }
            // Once that time has come, those messages aren't limited any more.
            let hasCome = future <= now.addingTimeInterval(SwiftDataStore.futureAllowance)
            return sent.time <= (hasCome ? max(through, future) : through)
        }
    }

    private static let fileSuffix = ".json"

    private func file(_ key: String) -> URL {
        directory.appending(path: key + Self.fileSuffix, directoryHint: .notDirectory)
    }

    /// Nil when the topic has no record yet. A damaged one is read as having
    /// forgotten everything up to now: an empty one would make every message
    /// new, and an error would keep the topic from ever being critical again.
    /// Any other failure throws.
    private func read(_ key: String) throws -> Record? {
        let data: Data
        do {
            // network-rule: a file this type wrote, never a remote URL
            data = try Data(contentsOf: file(key))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        if let record = try? JSONDecoder().decode(Record.self, from: data) { return record }
        var restarted = Record()
        restarted.forget(Sent(time: now().addingTimeInterval(SwiftDataStore.futureAllowance), originalTime: .distantFuture))
        return restarted
    }

    private func write(_ record: Record, _ key: String) throws {
        #if os(iOS)
        // The extension writes while the device is locked (#12).
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try JSONEncoder().encode(record).write(to: file(key), options: options)
    }

    /// Runs `body` while no other caller, in this process or the other one,
    /// is in here (#119, X-3b2875aee9). Two at once could both read a record
    /// without the message, and both be first.
    ///
    /// The lock belongs to the open file, so it holds between threads too, and
    /// goes when the process dies. It's a file of its own because `write`
    /// replaces a record's. Never waits for good: the system may have
    /// suspended the process that holds it.
    ///
    /// - Returns: nil when the lock couldn't be taken, or `body` threw.
    private func locked<T>(_ body: () throws -> T) -> T? {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: AttachmentFiles.protection
        )
        let path = directory.appending(path: "lock", directoryHint: .notDirectory).path(percentEncoded: false)
        let deadline = ContinuousClock.now + Self.lockWait
        while true {
            let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NONBLOCK | O_EXLOCK, 0o600)
            if descriptor >= 0 {
                defer { close(descriptor) }
                return try? body()
            }
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else { return nil }
            usleep(2_000)
        }
    }
}
