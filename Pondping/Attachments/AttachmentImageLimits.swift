//
//  AttachmentImageLimits.swift
//  Pondping
//

import Foundation
import ImageIO

/// Which attachment images may be decoded, from their header alone (#74).
///
/// The app checks before drawing one, and the extension before putting one on
/// a notification, where the system decodes it (#105, F-3aae09789d).
nonisolated enum AttachmentImageLimits {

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

    /// Whether the image at `url` is refused before any decode: its size is
    /// over `maxPixels` or can't be read. Separate so a test can tell a
    /// refusal from a decode that failed.
    static func isRefused(_ url: URL, maxPixels: Int = AttachmentImageLimits.maxPixels) -> Bool {
        guard let source = source(url) else { return true }
        return !accepts(source, maxPixels: maxPixels)
    }

    static func source(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func accepts(_ source: CGImageSource, maxPixels: Int) -> Bool {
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
}
