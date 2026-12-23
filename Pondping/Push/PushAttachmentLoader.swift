//
//  PushAttachmentLoader.swift
//  Pondping
//

import Foundation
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
        storage: AttachmentStorage,
        now: Date,
        isAgedOut: Bool
    ) -> AttachmentDecision {
        var capped = preferences
        if (capped.sizeLimit.bytes ?? .max) > (sizeLimit.bytes ?? .max) { capped.sizeLimit = sizeLimit }
        return AttachmentPolicy.decide(
            attachment, hasLocalCopy: false, origin: origin, preferences: capped, storage: storage, now: now,
            isAgedOut: isAgedOut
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

    init(
        files: AttachmentFiles,
        fetcher: any AttachmentFetching,
        credentials: any NtfyCredentialStoring,
        messages: any MessageStore,
        preferences: AttachmentPreferences,
        retention: RetentionRules,
        temporaryFiles: AttachmentTemporaryFiles = AttachmentTemporaryFiles(),
        measureStorage: (@Sendable () async -> AttachmentStorage)? = nil
    ) {
        self.files = files
        self.fetcher = fetcher
        self.credentials = credentials
        self.messages = messages
        self.preferences = preferences
        self.retention = retention
        self.temporaryFiles = temporaryFiles
        self.measureStorage = measureStorage
    }

    /// The kept file, or nil when the message has no attachment or it isn't
    /// to be fetched here. Errors are swallowed: a missing file never stops
    /// the text from showing, and the app's sweep tries again.
    func load(_ message: MessageSnapshot, server: ServerSnapshot, now: Date = .now) async -> URL? {
        guard let attachment = message.attachment,
              let url = URL(string: attachment.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }

        if let existing = files.existingFile(for: attachment.localPath) { return existing }

        let origin = AttachmentOrigin.of(url, serverAddresses: server.serverAddresses)
        let isAgedOut = retention.attachmentHasAgedOut(messageTime: message.time, isRead: message.isRead, now: now)
        // Decided first with room for anything, so the folder is walked only
        // for a file that would otherwise download.
        guard case .download = Self.decide(
            attachment, origin: origin, preferences: preferences, storage: .unlimited, now: now, isAgedOut: isAgedOut
        ) else { return nil }
        let storage: AttachmentStorage
        if let measureStorage {
            storage = await measureStorage()
        } else {
            storage = await files.measureStorage()
        }
        let decision = Self.decide(
            attachment, origin: origin, preferences: preferences, storage: storage, now: now, isAgedOut: isAgedOut
        )
        guard case .download(let allowsExpensiveNetwork, let maxBytes) = decision else { return nil }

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
                allowsExpensiveNetwork: allowsExpensiveNetwork,
                maxBytes: maxBytes,
                to: temporary
            )
            let path = AttachmentFiles.relativePath(for: message.id, name: attachment.name.text, type: attachment.type)
            let installed = try files.install(temporary, at: path)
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
    /// Not an image the app itself wouldn't decode (#105, F-3aae09789d,
    /// F-88c62a0034): the system decodes this one, with no tap, and what limit
    /// it applies isn't documented. The app still has the file.
    static func attach(
        _ file: URL,
        temporaryFiles: AttachmentTemporaryFiles = AttachmentTemporaryFiles(),
        apply: (UNNotificationAttachment) -> Bool
    ) -> Bool {
        guard !AttachmentImageLimits.isRefused(file) else { return false }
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
