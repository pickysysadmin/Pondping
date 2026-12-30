//
//  AttachmentView.swift
//  Pondping
//

import ImageIO
import os
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The detail's attachment (#10): the local copy when there is one, and
/// otherwise why there isn't, with a Download button where one can help.
///
/// "Expired" appears only when there's no local copy **and** the server's
/// copy has expired, which is the bug in the official app this fixes (ntfy-ios
/// PR 56). An image is drawn inline. Open shows a markdown file drawn (#147)
/// and anything else in Quick Look, and Share hands over the file.
struct AttachmentSection: View {

    @Environment(AppEnvironment.self) private var environment

    let message: MessageSnapshot
    let attachment: AttachmentSnapshot
    let typography: ListTypography

    @State private var previewURL: URL?
    /// The markdown file Open is showing (#147).
    @State private var document: AttachmentDocument?

    private var server: ServerSnapshot? {
        environment.sidebar.server(forSubscription: message.subscriptionID)
    }

    var body: some View {
        let server = server
        let state = environment.attachments.state(for: message, server: server)
        let origin = Self.origin(of: attachment, server: server)
        VStack(alignment: .leading, spacing: Spacing.medium) {
            if case .local(let url) = state, AttachmentKind.isImage(attachment, file: url) {
                Button {
                    previewURL = url
                } label: {
                    AttachmentImage(url: url, maxPixelSize: 2048)
                        .frame(maxWidth: .infinity, maxHeight: 480)
                        .clipShape(.rect(cornerRadius: Metrics.cornerRadius * 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Image: \(attachment.name.text)")
                .accessibilityHint("Opens the image full screen.")
                .accessibilityIdentifier("detail.attachment.image")
            }

            HStack(alignment: .top, spacing: Spacing.medium) {
                Image(systemName: "paperclip")
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(attachment.name.text)
                        .font(typography.detailBody)
                        .foregroundStyle(Palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let size = attachment.size {
                        Text(size.formatted(.byteCount(style: .file)))
                            .font(typography.messageTag)
                            .foregroundStyle(Palette.secondaryText)
                    }
                    status(state, origin: origin)
                }
                Spacer(minLength: 0)
                if case .local(let url) = state {
                    localButtons(url)
                }
            }

            if let title = Self.downloadTitle(for: state) {
                Button(title) {
                    Task { await environment.attachments.download(message.id) }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("detail.attachment.download")
            }
        }
        .padding(Spacing.medium)
        .background(Palette.selection, in: .rect(cornerRadius: Metrics.cornerRadius * 2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detail.attachment")
        .quickLookPreview($previewURL)
        .sheet(item: $document) { AttachmentTextView(document: $0, typography: typography) }
    }

    /// Quick Look, unless the file is markdown Pondping can draw (#147) and
    /// the reader hasn't turned Render Markdown off.
    private func open(_ url: URL) async {
        if environment.settings.rendersMarkdown, AttachmentMarkdown.isMarkdown(message, attachment, file: url),
           let blocks = await AttachmentMarkdown.blocks(of: url) {
            document = AttachmentDocument(name: attachment.name, file: url, blocks: blocks)
        } else {
            previewURL = url
        }
    }

    @ViewBuilder
    private func status(_ state: AttachmentState, origin: AttachmentOrigin?) -> some View {
        HStack(spacing: Spacing.small) {
            if state == .downloading {
                ProgressView().controlSize(.small)
            }
            Text(Self.statusText(for: state, attachment: attachment, origin: origin, now: .now))
                .font(typography.messageTag)
                .foregroundStyle(state == .expired ? Palette.primaryText : Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("detail.attachment.status")
    }

    private func localButtons(_ url: URL) -> some View {
        HStack(spacing: Spacing.small) {
            Button {
                Task { await open(url) }
            } label: {
                Label("Open", systemImage: "eye")
            }
            .accessibilityIdentifier("detail.attachment.open")
            ShareLink(item: url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("detail.attachment.share")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    // MARK: - Wording

    /// Where the file lives, decided as the downloader decides it, against
    /// the subscription's server. Nil when the server or the URL is unknown,
    /// which reads as an own-server file: nothing is named that we can't
    /// place.
    nonisolated static func origin(of attachment: AttachmentSnapshot, server: ServerSnapshot?) -> AttachmentOrigin? {
        guard let server, let url = URL(string: attachment.url) else { return nil }
        return AttachmentOrigin.of(url, serverAddresses: server.serverAddresses)
    }

    /// An external file keeps naming its host after the tap (#57), so it's
    /// still clear later that it came from outside the reader's server.
    ///
    /// The host is the link's, not where a redirect ended. Since #50 a tapped
    /// download without credentials follows redirects anywhere, as a browser
    /// does, and this line describes the link the reader chose, which is
    /// what they were asked about before the tap.
    ///
    /// Every state that offers Download names it too (#98, F-1e24cda169). An
    /// aged-out file said "The server still has it", so one tap contacted a
    /// publisher's host the reader took for their own server.
    nonisolated static func statusText(
        for state: AttachmentState,
        attachment: AttachmentSnapshot,
        origin: AttachmentOrigin?,
        now: Date
    ) -> String {
        let text = baseStatusText(for: state, attachment: attachment, now: now)
        guard case .external(let host) = origin else { return text }
        switch state {
        case .local: return "\(text) Downloaded from \(host)."
        case .available(.external): return text
        case .available(.agedOut):
            return "Removed from this device by your attachment retention setting. Hosted on \(host). Downloading it sends a request to that host."
        case .available, .waitingForWiFi, .failed: return "\(text) Hosted on \(host)."
        case .downloading, .expired, .removed: return text
        }
    }

    private nonisolated static func baseStatusText(for state: AttachmentState, attachment: AttachmentSnapshot, now: Date) -> String {
        switch state {
        case .local:
            AttachmentPolicy.isExpired(attachment, now: now)
                ? "Kept on this device. The server's copy has expired."
                : "Kept on this device."
        case .downloading:
            "Downloading…"
        case .waitingForWiFi:
            "Waiting for Wi-Fi."
        case .available(nil):
            "Not downloaded yet."
        case .available(.external(let host)):
            "Hosted on \(host). Downloading it sends a request to that host."
        case .available(.policyIsNever):
            "Automatic downloads are off."
        case .available(.overSizeLimit):
            "Larger than your download limit."
        case .available(.agedOut):
            "Removed from this device by your attachment retention setting. The server still has it."
        case .available(.storageLimitReached):
            "Attachments on this device have reached Pondping's \(AttachmentStorage.totalLimit.formatted(.byteCount(style: .file))) limit. A shorter attachment retention setting frees room."
        case .available(.topicLimitReached):
            "This topic's attachments take up more than \(AttachmentStorage.topicLimit.formatted(.byteCount(style: .file))), half of Pondping's limit, so its new files don't download by themselves. A shorter attachment retention setting frees room."
        case .available(.lowOnSpace):
            "This device is low on storage."
        case .available(.alreadyDownloaded), .available(.expired):
            "Not downloaded yet."
        case .failed(let message):
            message
        case .expired:
            "Expired. The server no longer has this file, and it wasn't downloaded."
        case .removed:
            "Removed from this device by your attachment retention setting. The server's copy has expired."
        }
    }

    /// Nil where a button can't help: it's here, it's on its way, or it's
    /// gone.
    nonisolated static func downloadTitle(for state: AttachmentState) -> String? {
        switch state {
        case .local, .downloading, .expired, .removed: nil
        case .failed: "Try Again"
        case .available, .waitingForWiFi: "Download"
        }
    }
}

/// Whether an attachment is something to draw inline.
nonisolated enum AttachmentKind {
    static func isImage(_ attachment: AttachmentSnapshot, file: URL?) -> Bool {
        if let type = attachment.type, let uti = UTType(mimeType: type) {
            return uti.conforms(to: .image)
        }
        if let ext = file?.pathExtension, let uti = UTType(filenameExtension: ext) {
            return uti.conforms(to: .image)
        }
        return false
    }
}

// MARK: - Images

/// A local image, decoded off the main actor at the size it's drawn.
///
/// Downsampled with ImageIO rather than loaded whole: a phone's photo is 12
/// megapixels, about 48 MB decoded, and the list may draw a dozen thumbnails.
struct AttachmentImage: View {

    let url: URL
    let maxPixelSize: Int
    var contentMode: ContentMode = .fit

    @State private var image: CGImage?
    @State private var didFail = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if didFail {
                Image(systemName: "photo")
                    .foregroundStyle(Palette.tertiaryText)
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            let loaded = await AttachmentImageCache.shared.image(at: url, maxPixelSize: maxPixelSize)
            // Cancelled, the view is gone or has another image to show.
            guard !Task.isCancelled else { return }
            image = loaded
            didFail = loaded == nil
        }
    }
}

/// Decoded thumbnails, keyed by file and size, so scrolling the list back
/// over a row doesn't decode its image again.
nonisolated final class AttachmentImageCache: @unchecked Sendable {

    static let shared = AttachmentImageCache()

    private let cache = NSCache<NSString, CGImageBox>()

    /// One decode at a time (#74). The list asks for every visible row's
    /// thumbnail at once, so with a decode free to run per row, a screen of
    /// images at the cap could need several full bitmaps together.
    private let decodeQueue = DispatchQueue(label: "ca.pickysysadmin.Pondping.attachment-images", qos: .userInitiated)

    /// Decodes running now, and the most that ever ran together, so a test
    /// can hold `decodeQueue` to one at a time (I16b).
    private let decodes = OSAllocatedUnfairLock(initialState: (running: 0, peak: 0, total: 0))
    var peakConcurrentDecodes: Int { decodes.withLock { $0.peak } }
    /// Every decode started, so a test can see one skipped (#105).
    var decodeCount: Int { decodes.withLock { $0.total } }

    @concurrent
    func image(at url: URL, maxPixelSize: Int, maxPixels: Int = AttachmentImageLimits.maxPixels) async -> CGImage? {
        let key = "\(url.path(percentEncoded: false))#\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) { return cached.image }
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decodeQueue.async {
                    // The row has gone, so the ones still on screen don't wait
                    // behind it (#105, X-cc0469e6a0). ImageIO can take half a
                    // second over a crafted file.
                    guard !isCancelled.withLock({ $0 }) else { return continuation.resume(returning: nil) }
                    self.decodes.withLock { $0.running += 1; $0.total += 1; $0.peak = max($0.peak, $0.running) }
                    let image = Self.decode(url, maxPixelSize: maxPixelSize, maxPixels: maxPixels)
                    self.decodes.withLock { $0.running -= 1 }
                    continuation.resume(returning: image)
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
        if let image { cache.setObject(CGImageBox(image), forKey: key) }
        return image
    }

    private static func decode(_ url: URL, maxPixelSize: Int, maxPixels: Int) -> CGImage? {
        guard let source = AttachmentImageLimits.source(url),
              AttachmentImageLimits.accepts(source, maxPixels: maxPixels) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private final class CGImageBox: Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
}
