//
//  PushAttachmentLoader.swift
//  Pondping
//

import Foundation
import os
import UserNotifications

/// Downloads a pushed message's attachment in the Notification Service
/// Extension and keeps it, so the app has it even if it isn't opened before
/// the server's copy expires (#10, #12, #33). An image also goes on the
/// notification.
///
/// The same rules as the app's `AttachmentDownloader`, through the same
/// `AttachmentPolicy`: the reader's policy and cap (read from the App Group
/// mirror, `ExtensionPreferences`), and only files on the subscription's own
/// server. An external link waits for a tap in the app, decided in #10.
///
/// **Every type, not only images (#33).** Until #33 this fetched `image/*`
/// only and left other files for the app's next sweep. But the app sweeps
/// only when it's opened, or in a background refresh iOS may not run before
/// the server's copy expires (three hours by default). A 9 kB `.txt` that
/// arrived at night said "Expired" by morning, which is the bug #10 set out
/// to fix. The extension is the one place that reliably runs while the
/// server still has the file.
///
/// **At most `sizeLimit`**, whatever the reader's cap, because the extension
/// has about 30 seconds and the notification waits for the download. A bigger
/// file is left for the app's sweep. Memory isn't the limit: the fetcher
/// streams to disk in 256 KB chunks, and nothing is decoded here
/// (`17-extension-memory.md`).
///
/// **The same room on disk as the app (#71).** Each push adds up to 5 MB, so
/// without it a flood filled the device while the app was closed
/// (X-ce32bced31). `load` measures `Attachments/` and the volume before every
/// download and `decide` takes the result.
///
/// **The same attachment retention (#101).** A replayed or very late push for a
/// stored message brought back a file that retention had removed.
nonisolated struct PushAttachmentLoader: Sendable {

    /// Settings' smallest cap, well under the 10 MB Apple allows for an image
    /// attachment, so it arrives in a few seconds on a slow connection.
    static let sizeLimit = AttachmentSizeLimit.mb5

    /// Whether a kept file also goes on the notification. Only images: a
    /// notification can't usefully preview a log or a PDF, and the system
    /// refuses types it doesn't know. Everything else is only kept.
    static func showsInNotification(_ attachment: AttachmentSnapshot) -> Bool {
        attachment.type?.lowercased().hasPrefix("image/") == true
    }

    /// What the extension does with this attachment: the app's decision, with
    /// the cap lowered to `sizeLimit`. Separate from `load` so the tests can
    /// check it without a store.
    static func decide(
        _ attachment: AttachmentSnapshot,
        origin: AttachmentOrigin,
        preferences: AttachmentPreferences,
        topic: UUID,
        storage: AttachmentStorage,
        now: Date,
        isAgedOut: Bool
    ) -> AttachmentDecision {
        var capped = preferences
        if (capped.sizeLimit.bytes ?? .max) > (sizeLimit.bytes ?? .max) { capped.sizeLimit = sizeLimit }
        return AttachmentPolicy.decide(
            attachment, hasLocalCopy: false, origin: origin, preferences: capped, topic: topic, storage: storage,
            now: now, isAgedOut: isAgedOut
        )
    }

    let files: AttachmentFiles
    let fetcher: any AttachmentFetching
    let credentials: any NtfyCredentialStoring
    let messages: any MessageStore
    let preferences: AttachmentPreferences
    let retention: RetentionRules
    let temporaryFiles: AttachmentTemporaryFiles
    /// Stands in for `AttachmentFiles.measureStorage()` in tests (#71).
    var measureStorage: (@Sendable () async -> AttachmentStorage)?
    /// The room other pushes under way in this process hold (#126). A
    /// parameter so a test can have its own.
    var reservations: AttachmentReservations = .shared

    init(
        files: AttachmentFiles,
        fetcher: any AttachmentFetching,
        credentials: any NtfyCredentialStoring,
        messages: any MessageStore,
        preferences: AttachmentPreferences,
        retention: RetentionRules,
        temporaryFiles: AttachmentTemporaryFiles = AttachmentTemporaryFiles(),
        measureStorage: (@Sendable () async -> AttachmentStorage)? = nil,
        reservations: AttachmentReservations = .shared
    ) {
        self.files = files
        self.fetcher = fetcher
        self.credentials = credentials
        self.messages = messages
        self.preferences = preferences
        self.retention = retention
        self.temporaryFiles = temporaryFiles
        self.measureStorage = measureStorage
        self.reservations = reservations
    }

    /// The kept file, or nil when the message has no attachment or it isn't
    /// to be fetched here. Errors are swallowed: a missing file never stops
    /// the text from showing, and the app's sweep tries again.
    ///
    /// - Parameter isRepeatedPush: an earlier push for this message already
    ///   got this far, so nothing is downloaded again (#126, X-f55c727aee):
    ///   anyone can post a poll ID to the relay again, and each copy of a file
    ///   that wasn't kept cost another download. The app's sweep still takes
    ///   it. A file that was kept is returned as before.
    func load(
        _ message: MessageSnapshot, server: ServerSnapshot, isRepeatedPush: Bool, now: Date = .now
    ) async -> URL? {
        guard let attachment = message.attachment,
              let url = URL(string: attachment.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }

        if let existing = files.existingFile(for: attachment.localPath) { return existing }
        if isRepeatedPush { return nil }

        let origin = AttachmentOrigin.of(url, serverAddresses: server.serverAddresses)
        let isAgedOut = retention.attachmentHasAgedOut(messageTime: message.time, isRead: message.isRead, now: now)
        // Decided first with room for anything, so the folder is walked only
        // for a file that would otherwise download.
        let topic = message.id.subscriptionID
        let decide = { @Sendable (storage: AttachmentStorage) in
            Self.decide(
                attachment, origin: origin, preferences: self.preferences, topic: topic, storage: storage, now: now,
                isAgedOut: isAgedOut
            )
        }
        guard case .download = decide(.unlimited) else { return nil }
        // Read before the walk: a push that installs its file during it has
        // given up its reservation by the time this one decides.
        let kept = reservations.kept
        let storage: AttachmentStorage
        if let measureStorage {
            storage = await measureStorage()
        } else {
            storage = await files.measureStorage()
        }
        let hold = reservations.reserve(topic: topic, measured: storage, keptBefore: kept, decide: decide)
        guard let hold else { return nil }
        // Every way out gives the room back: a failed or cancelled download
        // included. A kept file has given it up already.
        defer { reservations.release(hold.id) }

        var login: NtfyCredentials?
        if origin == .server, server.authKind != .none, let address = try? NtfyServerURL(server.baseURL) {
            login = (try? credentials.load(for: address)) ?? nil
        }
        // Deleted on every way out; once installed, it's gone (#101).
        let temporary = temporaryFiles.newFile()
        defer { temporaryFiles.remove(temporary) }
        do {
            // Nobody tapped, so no redirect off the server's origin (#50).
            try await fetcher.fetch(
                url,
                credentials: login,
                followsRedirectsOffOrigin: false,
                allowsExpensiveNetwork: hold.allowsExpensiveNetwork,
                maxBytes: hold.maxBytes,
                to: temporary
            )
            let path = AttachmentFiles.relativePath(for: message.id, name: attachment.name.text, type: attachment.type)
            let installed = try files.install(temporary, at: path)
            reservations.keep(hold.id, bytes: AttachmentFiles.allocatedSize(ofFile: installed))
            let recorded = try await messages.setAttachmentLocalPath(path, id: message.id, attachmentURL: attachment.url)
            guard recorded else {
                files.remove([path])
                return nil
            }
            return installed
        } catch {
            return nil
        }
    }

    /// Puts a kept image on the notification, and says whether it did.
    ///
    /// `UNNotificationAttachment` moves the file it's given into its own
    /// store, so it gets a copy: the kept file is the app's. The copy is
    /// deleted unless `apply` took the attachment (#101). The system refuses a
    /// type it can't show, such as an SVG, and `apply` refuses once the
    /// extension's time ran out.
    ///
    /// Not a file with any image in it that the app itself wouldn't decode
    /// (#105, F-3aae09789d, F-88c62a0034; #126, F-b18fd599c2): the system
    /// decodes this one, with no tap, and which image it takes and what limit
    /// it applies aren't documented. The app still has the file.
    static func attach(
        _ file: URL,
        temporaryFiles: AttachmentTemporaryFiles = AttachmentTemporaryFiles(),
        apply: (UNNotificationAttachment) -> Bool
    ) -> Bool {
        guard !AttachmentImageLimits.isRefusedForNotification(file) else { return false }
        return temporaryFiles.withCopy(of: file) { copy in
            guard let attachment = try? UNNotificationAttachment(identifier: "image", url: copy) else { return false }
            return apply(attachment)
        }
    }

    /// How old a temporary file has to be before the extension counts it as
    /// left behind (#101): longer than the 30 seconds or so a push gets, since
    /// another push may be under way.
    static let leftoverAge: TimeInterval = 5 * 60
}

/// The room the extension's downloads under way may still write (#126,
/// F-91976316d5). One process runs several pushes at once, and each measured
/// only what was installed, so all of them counted on the same room. The app's
/// downloader keeps the same account (`AttachmentDownloader.reservations`).
///
/// The app and the extension are separate processes and don't share it: what
/// one has under way, the other doesn't see.
nonisolated final class AttachmentReservations: Sendable {

    /// The one every push in this process uses.
    static let shared = AttachmentReservations()

    struct Hold: Sendable, Equatable {
        let id: UUID
        let allowsExpensiveNetwork: Bool
        let maxBytes: Int64
    }

    private struct State {
        var held: [UUID: (topic: UUID, bytes: Int64)] = [:]
        var kept: [UUID: Int64] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What this process's pushes have installed, by topic.
    var kept: [UUID: Int64] { state.withLock { $0.kept } }

    /// Decides with every other hold counted, and takes this one in the same
    /// step, so two pushes can't both decide on the same room. Nil when the
    /// decision isn't to download.
    ///
    /// - Parameter keptBefore: `kept` as it was before `measured` was.
    func reserve(
        topic: UUID,
        measured: AttachmentStorage,
        keptBefore: [UUID: Int64],
        decide: @Sendable (AttachmentStorage) -> AttachmentDecision
    ) -> Hold? {
        state.withLock { state in
            var storage = measured
            for (topic, bytes) in state.kept {
                storage = storage.adding(bytes - (keptBefore[topic] ?? 0), topic: topic)
            }
            for held in state.held.values { storage = storage.adding(held.bytes, topic: held.topic) }
            guard case .download(let allowsExpensiveNetwork, let maxBytes) = decide(storage) else { return nil }
            let hold = Hold(id: UUID(), allowsExpensiveNetwork: allowsExpensiveNetwork, maxBytes: maxBytes)
            state.held[hold.id] = (topic, maxBytes)
            return hold
        }
    }

    /// The file is installed: its size counts now, not its cap.
    func keep(_ id: UUID, bytes: Int64) {
        state.withLock { state in
            guard let held = state.held.removeValue(forKey: id) else { return }
            state.kept[held.topic, default: 0] += bytes
        }
    }

    /// Nothing was kept. Nothing to do after `keep`.
    func release(_ id: UUID) {
        state.withLock { _ = $0.held.removeValue(forKey: id) }
    }
}
