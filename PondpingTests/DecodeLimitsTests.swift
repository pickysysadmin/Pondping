//
//  DecodeLimitsTests.swift
//  PondpingTests
//

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pondping

/// Bodies and attachments built to exhaust memory or the stack (#74, second
/// security audit). See `docs/notes/42-image-size-and-markdown-depth.md` for
/// what was measured.
///
/// Swift Testing runs these on the cooperative pool's 512 KB stacks, the
/// size of the notification extension's threads, which is where the deep
/// markdown failed first: before the cap, the first test crashed the run.
@Suite("Image pixel limits and markdown nesting depth (#74)")
struct DecodeLimitsTests {

    // MARK: - O-002: markdown nesting

    /// The deepest chain of blocks in `blocks`, counting a quote or a list
    /// as one level each.
    private static func nesting(_ blocks: [MarkdownBlock]) -> Int {
        blocks.map { block in
            switch block {
            case .quote(let inner): 1 + nesting(inner)
            case .list(_, let items): 1 + nesting(items.flatMap(\.blocks))
            default: 0
            }
        }.max() ?? 0
    }

    // THREAT-MODEL I18a
    @Test("O-002: 32,000 nested quotes, the stored body's cap, show as plain text")
    func quotesAtTheBodyCap() {
        let source = String(repeating: ">", count: 32_000) + " word"
        #expect(MarkdownDocument.blocks(from: source) == [.paragraph(AttributedString(source))])
        #expect(MarkdownDocument.plainText(from: source).hasSuffix("word"))
    }

    // THREAT-MODEL I18a
    @Test("O-002: quotes 100 deep are parsed, and drawn no deeper than maxDepth")
    func quotesFoldIntoMaxDepth() {
        let source = String(repeating: ">", count: MarkdownDocument.maxQuoteMarkers) + " word *em*"
        let blocks = MarkdownDocument.blocks(from: source)
        // maxDepth components: maxDepth - 1 quotes and the paragraph.
        #expect(Self.nesting(blocks) == MarkdownDocument.maxDepth - 1)
        #expect(MarkdownDocument.plainText(blocks) == "word em")
    }

    @Test("O-002: lists stop at the parser's own limit and are drawn no deeper than maxDepth")
    func deepListsFold() {
        let source = (0..<150).map { String(repeating: " ", count: $0 * 2) + "- item" }.joined(separator: "\n")
        let blocks = MarkdownDocument.blocks(from: source)
        #expect(Self.nesting(blocks) <= MarkdownDocument.maxDepth)
        #expect(MarkdownDocument.plainText(blocks).hasPrefix("item item"))
    }

    @Test("O-002: shallow nesting is untouched")
    func shallowNesting() {
        let blocks = MarkdownDocument.blocks(from: "> one\n>> two\n\n- a\n  - b")
        #expect(blocks.count == 2)
        #expect(Self.nesting(Array(blocks.prefix(1))) == 2)
        #expect(Self.nesting(Array(blocks.suffix(1))) == 2)
        #expect(MarkdownDocument.plainText(blocks) == "one two a b")
    }

    // THREAT-MODEL I18a
    @Test("O-002: the pre-parse check counts a line's leading quote markers only")
    func quoteMarkerCount() {
        let limit = MarkdownDocument.maxQuoteMarkers
        #expect(!MarkdownDocument.quotesTooDeep(String(repeating: ">", count: limit) + " x"))
        #expect(MarkdownDocument.quotesTooDeep(String(repeating: ">", count: limit + 1) + " x"))
        // CommonMark allows spaces before each marker.
        #expect(MarkdownDocument.quotesTooDeep(String(repeating: "  > ", count: limit + 1) + "x"))
        #expect(MarkdownDocument.quotesTooDeep("ok\n" + String(repeating: "\t>", count: limit + 1)))
        // Each line counts on its own, and `>` after text isn't a marker.
        #expect(!MarkdownDocument.quotesTooDeep(String(repeating: ">>>>>>>>>>\n", count: 100)))
        #expect(!MarkdownDocument.quotesTooDeep("x" + String(repeating: ">", count: limit * 2)))
        #expect(!MarkdownDocument.quotesTooDeep("> a\r\n" + String(repeating: ">", count: limit)))
    }

    // THREAT-MODEL I18a
    @Test("F-e26be38c5d: a quote chain behind a list marker is counted", arguments: [
        "- ", "* ", "+ ", "1. ", "123456789) ", "> - ", "- * + ", "  -\t", "1. - ",
    ])
    func quotesBehindListMarker(prefix: String) {
        let limit = MarkdownDocument.maxQuoteMarkers
        #expect(!MarkdownDocument.quotesTooDeep(prefix + String(repeating: ">", count: limit - 1) + " x"))
        #expect(MarkdownDocument.quotesTooDeep(prefix + String(repeating: ">", count: limit + 1) + " x"))
        #expect(MarkdownDocument.quotesTooDeep("ok\n\n" + prefix + String(repeating: "> ", count: limit + 1) + "x"))
    }

    // THREAT-MODEL I18a
    @Test("F-e26be38c5d: 16,000 quotes in a list item show as plain text")
    func quotesInListItemAtScale() {
        let source = "- " + String(repeating: ">", count: 16_000) + " word"
        #expect(MarkdownDocument.blocks(from: source) == [.paragraph(AttributedString(source))])
    }

    @Test("F-e26be38c5d: ordinary lists and quotes are still parsed")
    func listsAndQuotesStillParse() {
        #expect(!MarkdownDocument.quotesTooDeep("- > quoted\n1. item\n> - a\n---\n12 > 3 and 4 > 5"))
        let blocks = MarkdownDocument.blocks(from: "- > quoted *em*")
        #expect(Self.nesting(blocks) == 2)
        #expect(MarkdownDocument.plainText(blocks) == "quoted em")
    }

    // MARK: - F-95eaf23e0b: attachment image size

    /// A real grey PNG, `width` by `height`.
    private static func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// `png` with its header rewritten to claim another size, and its checksum
    /// fixed. ImageIO reports no properties for it, since its data is too
    /// short for that size: an attacker's file needs real compressed rows
    /// (875 KB for 30000×30000 grey, measured in #74).
    private static func claiming(width: UInt32, height: UInt32, in png: Data) -> Data {
        var bytes = [UInt8](png)
        // Signature (8), length (4), "IHDR" (4), then width and height.
        for (offset, value) in [(16, width), (20, height)] {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        let crc = crc32(bytes[12..<29])
        for index in 0..<4 { bytes[29 + index] = UInt8(truncatingIfNeeded: crc >> (24 - 8 * index)) }
        return Data(bytes)
    }

    private static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    private static func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "DecodeLimitsTests-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    // THREAT-MODEL I16b
    @Test("F-95eaf23e0b: the pixel size comes from the header, and none means no decode")
    func pixelCountFromHeader() throws {
        let real = try #require(CGImageSourceCreateWithData(try Self.png(width: 300, height: 200) as CFData, nil))
        #expect(AttachmentImageLimits.pixelCount(of: real) == 60_000)

        let claimed = Self.claiming(width: 30_000, height: 30_000, in: try Self.png(width: 4, height: 4))
        let unreadable = try #require(CGImageSourceCreateWithData(claimed as CFData, nil))
        #expect(AttachmentImageLimits.pixelCount(of: unreadable) == nil)
        let url = try Self.write(claimed)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(AttachmentImageLimits.isRefused(url))
    }

    // THREAT-MODEL I16b
    @Test("F-95eaf23e0b: an image one row over the limit is refused before it's decoded")
    func hugeImageRefused() async throws {
        // 8001×8000 grey: 64,008,000 pixels, a 64 MB bitmap to build here.
        let url = try Self.write(try Self.png(width: 8_001, height: 8_000))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(AttachmentImageLimits.isRefused(url))
        #expect(await AttachmentImageCache().image(at: url, maxPixelSize: 192) == nil)
    }

    // THREAT-MODEL I16b
    @Test("F-95eaf23e0b: the limit decides, through the same path the list uses")
    func limitIsInclusive() async throws {
        let url = try Self.write(try Self.png(width: 300, height: 200))
        defer { try? FileManager.default.removeItem(at: url) }
        // A fresh cache each time, so the first result isn't served again.
        let refused = await AttachmentImageCache().image(at: url, maxPixelSize: 64, maxPixels: 59_999)
        #expect(refused == nil)
        let drawn = await AttachmentImageCache().image(at: url, maxPixelSize: 64, maxPixels: 60_000)
        #expect(drawn.map { max($0.width, $0.height) } == 64)
    }

    // THREAT-MODEL I16b
    @Test("F-95eaf23e0b: a screen of thumbnails decodes one image at a time")
    func decodesOneAtATime() async throws {
        let url = try Self.write(try Self.png(width: 2_000, height: 2_000))
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = AttachmentImageCache()
        // Distinct sizes, so each is a decode and not a cache hit.
        await withTaskGroup(of: Void.self) { group in
            for size in 0..<12 {
                group.addTask { _ = await cache.image(at: url, maxPixelSize: 100 + size) }
            }
        }
        #expect(cache.peakConcurrentDecodes == 1)
    }

    @Test("F-95eaf23e0b: the limit takes a 48-megapixel iPhone photo")
    func limitTakesPhonePhotos() {
        #expect(8_064 * 6_048 <= AttachmentImageLimits.maxPixels)
        #expect(AttachmentImageLimits.maxPixels < 100_000_000)
    }

    // MARK: - O-001: channel depth (#87)

    /// A 300×200 RGBA image at `bitsPerComponent` (8, 16, or 32 as float),
    /// written as `type`. ImageIO keeps that depth in the bitmap it builds.
    private static func deepImage(bitsPerComponent: Int, type: UTType) throws -> Data {
        var info = CGImageAlphaInfo.premultipliedLast.rawValue
        if bitsPerComponent == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        if bitsPerComponent == 32 { info |= CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 300, height: 200, bitsPerComponent: bitsPerComponent, bytesPerRow: 0,
            space: space, bitmapInfo: info
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // THREAT-MODEL I16b
    @Test("O-001: a deeper channel counts more against the limit", arguments: [
        (8, UTType.png, 1), (16, UTType.png, 2), (32, UTType.tiff, 4),
    ])
    func depthWeighsAgainstLimit(bitsPerComponent: Int, type: UTType, bytes: Int) async throws {
        let data = try Self.deepImage(bitsPerComponent: bitsPerComponent, type: type)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(AttachmentImageLimits.pixelCount(of: source) == 60_000)
        #expect(AttachmentImageLimits.bytesPerChannel(of: source) == bytes)
        #expect(AttachmentImageLimits.decodeWeight(of: source) == 60_000 * bytes)

        let url = try Self.write(data)
        defer { try? FileManager.default.removeItem(at: url) }
        // Through the list's own path: refused one under the weight, drawn at it.
        let refused = await AttachmentImageCache().image(at: url, maxPixelSize: 64, maxPixels: 60_000 * bytes - 1)
        #expect(refused == nil)
        let drawn = await AttachmentImageCache().image(at: url, maxPixelSize: 64, maxPixels: 60_000 * bytes)
        #expect(drawn != nil)
    }
}
