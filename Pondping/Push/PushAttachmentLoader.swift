//
//  PushAttachmentLoader.swift
//  Pondping
//

import Foundation

/// Downloads a pushed message's image in the Notification Service Extension
/// and keeps it, so the notification can show it and the app has it too (#10,
/// #12).
///
/// The same rules as the app's `AttachmentDownloader`, through the same
/// `AttachmentPolicy`: the reader's policy and cap (read from the App Group
/// mirror, `ExtensionPreferences`), and only files on the subscription's own
/// server. An external link waits for a tap in the app, decided in #10.
///
/// Two limits are tighter than the app's, because the extension has about 30
/// seconds and a memory ceiling of a few tens of megabytes:
/// - **Images only**, since that's all a notification can usefully preview
///   here. Other files are left for the app's next sweep
///   (`messagesAwaitingAttachment`).
/// - **At most `sizeLimit`**, whatever the reader's cap. A bigger image is left
///   for the app too.
nonisolated struct PushAttachmentLoader: Sendable {

    /// Settings' smallest cap, well under the 10 MB Apple allows for an image
    /// attachment, so it arrives in a few seconds on a slow connection.
    static let sizeLimit = AttachmentSizeLimit.mb5

    let files: AttachmentFiles
    let fetcher: any AttachmentFetching
    let credentials: any NtfyCredentialStoring
    let messages: any MessageStore
    let preferences: AttachmentPreferences

    /// The installed file, or nil when the message has no image to show or
    /// it isn't to be fetched here. Errors are swallowed: a missing image
    /// never stops the text from showing.
    func load(_ message: MessageSnapshot, server: ServerSnapshot, now: Date = .now) async -> URL? {
        guard let attachment = message.attachment,
              attachment.type?.lowercased().hasPrefix("image/") == true,
              let url = URL(string: attachment.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }

        if let existing = files.existingFile(for: attachment.localPath) { return existing }

        let origin = AttachmentOrigin.of(url, serverAddresses: [server.baseURL, server.reportedBaseURL].compactMap { $0 })
        var capped = preferences
        if (capped.sizeLimit.bytes ?? .max) > (Self.sizeLimit.bytes ?? .max) { capped.sizeLimit = Self.sizeLimit }
        let decision = AttachmentPolicy.decide(
            attachment,
            hasLocalCopy: false,
            origin: origin,
            preferences: capped,
            now: now
        )
        guard case .download(let allowsExpensiveNetwork, let maxBytes) = decision else { return nil }

        var login: NtfyCredentials?
        if origin == .server, server.authKind != .none, let address = try? NtfyServerURL(server.baseURL) {
            login = (try? credentials.load(for: address)) ?? nil
        }
        do {
            let temporary = try await fetcher.fetch(
                url,
                credentials: login,
                allowsExpensiveNetwork: allowsExpensiveNetwork,
                maxBytes: maxBytes
            )
            let path = AttachmentFiles.relativePath(for: message.id, name: attachment.name, type: attachment.type)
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

    /// A copy for `UNNotificationAttachment`, which moves the file it's given
    /// into its own store. Handing it the kept file would take it from the app.
    static func notificationCopy(of file: URL) -> URL? {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let copy = folder.appending(path: file.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: copy)
            return copy
        } catch {
            return nil
        }
    }
}
