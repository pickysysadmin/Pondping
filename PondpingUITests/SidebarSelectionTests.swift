//
//  SidebarSelectionTests.swift
//  PondpingUITests
//

import ImageIO
import XCTest

/// The selected sidebar row's contrast, measured from its pixels (#143).
///
/// The accessibility audit can't guard this. It passed with the count at 1.2:1,
/// because contrast under the iPad's glass sidebar is exempt
/// (`docs/notes/16-accessibility-and-performance.md`).
///
/// Skips on iPhone, where a selected row is covered by Pane 2 at once.
nonisolated final class SidebarSelectionTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testTheFocusedSelectionIsReadableInLight() throws { try check(theme: "Light") }

    @MainActor
    func testTheFocusedSelectionIsReadableInDark() throws { try check(theme: "Dark") }

    @MainActor
    private func check(theme: String) throws {
        try XCTSkipIf(UITest.isCompact, "an iPhone never shows a focused selection")
        let app = UITest.launch()

        XCTAssertTrue(UITest.openSettings(in: app))
        let segment = UITest.filterSegment(theme, in: app)
        XCTAssertTrue(segment.waitForExistence(timeout: 10))
        segment.tapOrClick()
        for inbox in ["urgent", "high"] {
            XCTAssertTrue(UITest.scrollTo("settings.priorityInbox.\(inbox)", in: app))
            UITest.flip("settings.priorityInbox.\(inbox)", in: app)
        }
        XCTAssertTrue(UITest.closeSettings(in: app))

        // CI is muted and has its own retention, so it draws both icons.
        let rows = [
            ("sidebar.row.all", "Unread", 2),
            ("sidebar.row.priority.urgent", "Urgent", 3),
            ("sidebar.row.priority.high", "High", 3),
            // Its monogram's tile has a background of its own, so it isn't counted.
            // The Mac's screenshot of the row starts after it (#18).
            ("sidebar.topic.ci-builds", "CI", 4),
        ]
        for (identifier, title, pieces) in rows {
            XCTAssertTrue(UITest.select(identifier, expectingTitle: title, in: app))
            // The selection fades in.
            RunLoop.current.run(until: .now.addingTimeInterval(1))
            let screenshot = UITest.element(identifier, in: app).screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "\(theme)-\(title)"
            attachment.lifetime = .keepAlways
            add(attachment)

            let row = try XCTUnwrap(RowPixels(png: screenshot.pngRepresentation))
            var contrasts = row.pieceContrasts()
            #if !os(macOS)
            if identifier.hasPrefix("sidebar.topic.") { contrasts.removeFirst() }
            #endif
            print("[Pondping UI test] \(theme) \(title): background \(row.background), \(contrasts)")
            // Or it measured the grey selection, which was never the problem.
            XCTAssertGreaterThan(row.background.max()! - row.background.min()!, 100,
                                 "\(theme) \(title) isn't on the focused selection: \(row.background)")
            XCTAssertEqual(contrasts.count, pieces, "\(theme) \(title): the title, icons and count")
            for contrast in contrasts {
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(theme) \(title): \(contrasts)")
            }
        }
    }
}

/// A row's screenshot in sRGB, split into the pieces drawn on it.
private struct RowPixels {
    private let pixels: [UInt8]
    private let width: Int
    private let height: Int
    /// The commonest colour, 0 to 255.
    let background: [Int]

    nonisolated init?(png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var counts: [[Int]: Int] = [:]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            counts[pixels[index..<index + 3].map(Int.init), default: 0] += 1
        }
        self.pixels = pixels
        self.width = width
        self.height = height
        background = counts.max { $0.value < $1.value }?.key ?? [0, 0, 0]
    }

    /// The best contrast in each piece, left to right. A piece is a run of
    /// columns with something drawn in them. Runs closer than a tenth of the
    /// row's height are one piece: the letters of a word, not the gap between
    /// a title and an icon. A fifth on the Mac, whose rows are shorter: a tenth
    /// split Urgent's "!!" in two (#18).
    ///
    /// Only the middle half of the height, a little in from the sides: the
    /// selection's corners are round, and what shows past them isn't on it.
    nonisolated func pieceContrasts() -> [Double] {
        let base = Self.luminance(background)
        #if os(macOS)
        let gap = height / 5
        #else
        let gap = height / 10
        #endif
        var pieces: [Double] = []
        var lastInk = -height
        for x in height / 8..<width - height / 8 {
            let best = (height / 4..<height * 3 / 4).map { y in
                let index = (y * width + x) * 4
                let luminance = Self.luminance(pixels[index..<index + 3].map(Int.init))
                return (max(luminance, base) + 0.05) / (min(luminance, base) + 0.05)
            }.max() ?? 1
            guard best > 1.1 else { continue }
            if x - lastInk > gap {
                pieces.append(best)
            } else {
                pieces[pieces.count - 1] = max(pieces[pieces.count - 1], best)
            }
            lastInk = x
        }
        return pieces
    }

    /// WCAG's relative luminance.
    private nonisolated static func luminance(_ color: [Int]) -> Double {
        let linear = color.map { component in
            let value = Double(component) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
