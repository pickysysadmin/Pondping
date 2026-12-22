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
/// PR 56). An image is drawn inline. Anything else opens in Quick Look or the
/// share sheet.
struct AttachmentSection: View {

    @Environment(AppEnvironment.self) private var environment

    let message: MessageSnapshot
    let attachment: AttachmentSnapshot
    let typography: ListTypography

    @State private var previewURL: URL?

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
                .accessibilityLabel("Image: \(attachment.name)")
                .accessibilityHint("Opens the image full screen.")
                .accessibilityIdentifier("detail.attachment.image")
            }

            HStack(alignment: .top, spacing: Spacing.medium) {
                Image(systemName: "paperclip")
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(attachment.name)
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
                previewURL = url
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

    /// The most pixels an image may have to be drawn (#74). Larger ones show
    /// the placeholder, and still open in Quick Look on a tap.
    ///
    /// **Why.** Asking ImageIO for a small thumbnail doesn't always keep it
    /// small: for an interlaced PNG or a BMP it builds the whole bitmap first
    /// and scales that down. Measured on macOS 27.3, an 8000×8000 interlaced
    /// PNG peaked at 260 MB for the list's 192-pixel thumbnail, and a
    /// 20000×20000 grey one, 389 KB on disk, at 404 MB. An RGBA one that
    /// size would be 1.6 GB, downloaded with no tap from the server's own
    /// file route (I14) and decoded each time its row is drawn. Ordinary
    /// PNG, JPEG, HEIC and TIFF stayed under 90 MB at 20000×20000, but
    /// which formats stream is ImageIO's business and can change, so the
    /// size is checked for every format, from the header, before any decode
    /// (reading it cost 8 MB at 30000×30000).
    ///
    /// 64 megapixels takes a 48-megapixel iPhone photo and most panoramas,
    /// and caps a full decode near 256 MB at 8 bits a channel.
    ///
    /// **Deeper channels count more (#87).** The full bitmap keeps the
    /// file's channel depth, so an 8000×8000 interlaced 16-bit PNG peaked at
    /// 493 MB and a 32-bit float TIFF or EXR at about 1 GB, both under 64
    /// megapixels. So the limit is on 8-bit-equivalent pixels: width ×
    /// height × bytes per channel (`decodeWeight`), which keeps every format
    /// near the same 256 MB.
    static let maxPixels = 64_000_000

    /// One decode at a time (#74). The list asks for every visible row's
    /// thumbnail at once, so with a decode free to run per row, a screen of
    /// images at the cap could need several full bitmaps together.
    private let decodeQueue = DispatchQueue(label: "ca.pickysysadmin.Pondping.attachment-images", qos: .userInitiated)

    /// Decodes running now, and the most that ever ran together, so a test
    /// can hold `decodeQueue` to one at a time (I16b).
    private let decodes = OSAllocatedUnfairLock(initialState: (running: 0, peak: 0))
    var peakConcurrentDecodes: Int { decodes.withLock { $0.peak } }

    @concurrent
    func image(at url: URL, maxPixelSize: Int, maxPixels: Int = AttachmentImageCache.maxPixels) async -> CGImage? {
        let key = "\(url.path(percentEncoded: false))#\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) { return cached.image }
        let image: CGImage? = await withCheckedContinuation { continuation in
            decodeQueue.async {
                self.decodes.withLock { $0.running += 1; $0.peak = max($0.peak, $0.running) }
                let image = Self.decode(url, maxPixelSize: maxPixelSize, maxPixels: maxPixels)
                self.decodes.withLock { $0.running -= 1 }
                continuation.resume(returning: image)
            }
        }
        if let image { cache.setObject(CGImageBox(image), forKey: key) }
        return image
    }

    private static func decode(_ url: URL, maxPixelSize: Int, maxPixels: Int) -> CGImage? {
        guard let source = source(url), accepts(source, maxPixels: maxPixels) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Whether the image at `url` is refused before any decode: its size is
    /// over `maxPixels` or can't be read. Separate so a test can tell a
    /// refusal from a decode that failed.
    static func isRefused(_ url: URL, maxPixels: Int = AttachmentImageCache.maxPixels) -> Bool {
        guard let source = source(url) else { return true }
        return !accepts(source, maxPixels: maxPixels)
    }

    private static func source(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func accepts(_ source: CGImageSource, maxPixels: Int) -> Bool {
        guard let weight = decodeWeight(of: source) else { return false }
        return weight <= maxPixels
    }

    /// The pixel count scaled by bytes per channel, so a 16-bit image counts
    /// twice and a 32-bit float one four times (#87). Nil, so no decode,
    /// when the size can't be read, the depth is past 32 bits or the product
    /// overflows.
    static func decodeWeight(of source: CGImageSource) -> Int? {
        guard let pixels = pixelCount(of: source),
              let bytes = bytesPerChannel(of: source)
        else { return nil }
        let (weight, overflow) = pixels.multipliedReportingOverflow(by: bytes)
        return overflow ? nil : weight
    }

    /// The bytes ImageIO keeps per channel when it builds the bitmap, from
    /// the header's bits per component (#87). Measured on macOS 27.3, the
    /// peak follows the depth: 16-bit PNG and half-float EXR took twice the
    /// 8-bit peak, 32-bit float TIFF and EXR four times. A header with no
    /// depth gets the deepest that measured, 4, since a guess has to be the
    /// costly one. Every common format reports it (JPEG, HEIC, GIF, BMP:
    /// 8). In-between depths round up to the channel CoreGraphics builds,
    /// and past 32 bits nothing is decoded.
    static func bytesPerChannel(of source: CGImageSource) -> Int? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let depth = properties[kCGImagePropertyDepth] as? Int
        else { return 4 }
        switch depth {
        case 1...8: return 1
        case 9...16: return 2
        case 17...32: return 4
        default: return nil
        }
    }

    /// The first image's width times height, read from its header without
    /// decoding it. Nil when the header doesn't say, isn't positive or
    /// overflows: an image whose size can't be read isn't decoded.
    static func pixelCount(of source: CGImageSource) -> Int? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? nil : pixels
    }

    private final class CGImageBox: Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
}
