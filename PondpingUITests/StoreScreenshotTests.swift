//
//  StoreScreenshotTests.swift
//  PondpingUITests
//

import XCTest
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Captures the App Store and website screenshots (#142), light and dark.
/// Adapted from Pondscroll's `StoreScreenshotTests`.
///
/// Skips unless `scripts/store-screenshots.sh` launched it, so a suite run
/// passes over it in milliseconds. Unlike Pondscroll's, it needs no server or
/// account: the app shows `StoreScreenshotFixture`'s made-up messages, offline
/// like every other UI test.
///
/// Each shot is an `XCTAttachment` kept always. The script exports them from
/// the result bundle by name.
nonisolated final class StoreScreenshotTests: XCTestCase {

    /// `StoreScreenshotFixture.argument`.
    private static let fixture = "-PondpingUITestStoreScreenshots"
    /// `StoreScreenshotFixture.markdownMessageID` and `imageMessageID`.
    private static let markdownMessage = "shotBackup"
    private static let imageMessage = "shotCamera"

    /// The app under test, for the Mac's window screenshots.
    @MainActor private var app: XCUIApplication?
    @MainActor private var isDark = false

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testLight() throws { try capture(theme: "Light") }

    @MainActor
    func testDark() throws { try capture(theme: "Dark") }

    @MainActor
    private func capture(theme: String) throws {
        guard ProcessInfo.processInfo.environment["PONDPING_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Store screenshots run only from scripts/store-screenshots.sh")
        }
        isDark = theme == "Dark"

        #if os(iOS)
        // The keyboard and system alerts follow the system. The app follows its
        // own App Theme, chosen below on every platform, because a Mac has no
        // per-test appearance.
        XCUIDevice.shared.appearance = isDark ? .dark : .light
        if !UITest.isCompact { XCUIDevice.shared.orientation = .landscapeLeft }
        #endif

        let app = UITest.launch(UITest.base + [Self.fixture])
        self.app = app

        XCTAssertTrue(UITest.element("sidebar.topic.backups", in: app).waitForExistence(timeout: 20), "nothing was seeded")
        XCTAssertTrue(UITest.openSettings(in: app))
        let segment = UITest.filterSegment(theme, in: app)
        XCTAssertTrue(segment.waitForExistence(timeout: 10))
        segment.tapOrClick()
        XCTAssertTrue(UITest.isChosen(segment))
        settle()
        #if os(macOS)
        shot("06-settings", window: app.windows["Settings"])
        #else
        shot("06-settings")
        #endif
        XCTAssertTrue(UITest.closeSettings(in: app))

        // The iPad and the Mac show both panes, so one shot covers the two.
        if UITest.isCompact {
            settle()
            shot("01-topics")
        }
        XCTAssertTrue(UITest.select("sidebar.row.all", expectingTitle: "Unread", in: app))
        settle()
        shot(UITest.isCompact ? "02-unread" : "01-topics-and-unread")

        open(Self.markdownMessage, in: app)
        shot("03-message")

        XCTAssertTrue(UITest.openTypography("detail.typography", in: app, expecting: "type.body.larger"))
        settle()
        #if os(macOS)
        // The popover is its own window and can hang past the main one.
        shot("05-text-size", popover: app.popovers.firstMatch)
        #else
        shot("05-text-size")
        #endif
        XCTAssertTrue(UITest.dismissPopover("type.body.larger", in: app))
        XCTAssertTrue(UITest.goBack(in: app))

        open(Self.imageMessage, in: app)
        XCTAssertTrue(UITest.element("detail.attachment.image", in: app).waitForExistence(timeout: 10))
        settle()
        shot("04-attachment")
        XCTAssertTrue(UITest.goBack(in: app))

        addServerShot(in: app)
    }

    /// Add Server with a sign-in filled in and tested, all of it made up.
    @MainActor
    private func addServerShot(in app: XCUIApplication) {
        UITest.showSidebar(in: app)
        let add = UITest.element("sidebar.add", in: app)
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tapOrClick()
        #if os(macOS)
        let item = app.menuItems["sidebar.addServer"].firstMatch
        #else
        let item = app.buttons["sidebar.addServer"].firstMatch
        #endif
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tapOrClick()

        let address = UITest.element("addServer.address", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        UITest.type("ntfy.example.org", into: address)
        UITest.choose("Username & Password", in: "addServer.auth", app: app)
        UITest.type("pondkeeper", into: UITest.element("addServer.username", in: app))
        // Return puts the keyboard away on iOS, so it doesn't cover the
        // result. On the Mac it would press Add.
        #if os(macOS)
        let submit = ""
        #else
        let submit = "\n"
        #endif
        UITest.type("not-a-password" + submit, into: UITest.element("addServer.password", in: app))
        XCTAssertTrue(UITest.scrollTo("addServer.test", in: app))
        UITest.element("addServer.test", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("addServer.connected", in: app).waitForExistence(timeout: 10))
        settle()
        shot("07-add-server")
    }

    @MainActor
    private func open(_ message: String, in app: XCUIApplication) {
        XCTAssertTrue(UITest.scrollTo("messages.row.\(message)", in: app))
        UITest.element("messages.row.\(message)", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("detail.title", in: app).waitForExistence(timeout: 10))
        settle()
    }

    // MARK: - Shots

    /// The PNG is redrawn upright first. A landscape iPad screenshot comes
    /// back as portrait pixels plus an orientation flag, and App Store Connect
    /// checks pixel dimensions, so 2064x2752 with a rotate flag isn't a valid
    /// landscape 13-inch shot. Redrawing applies the rotation to the pixels.
    @MainActor
    private func shot(_ name: String, window: XCUIElement? = nil, popover: XCUIElement? = nil) {
        #if canImport(UIKit)
        let image = XCUIScreen.main.screenshot().image
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let upright = UIGraphicsImageRenderer(size: image.size, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        let attachment = XCTAttachment(data: upright, uniformTypeIdentifier: "public.png")
        #else
        // The window, not the screen: a macOS screen shot is the whole desktop.
        // The script pads it out to a 16:10 App Store size.
        guard let target = window ?? app?.windows.firstMatch,
              let png = Self.windowShot(target, popover: popover, isDark: isDark)
        else {
            XCTFail("Couldn't take the \(name) shot")
            return
        }
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        #endif
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    #if os(macOS)
    /// macOS 27's corner radii, in points: a window with a toolbar, and a
    /// popover. Measured from the shots, not documented anywhere. Slightly
    /// generous is the safe side: it trims a hair of the window's own edge
    /// rather than leaving whatever is behind the corner showing.
    private static let windowCornerRadius: CGFloat = 24
    private static let popoverCornerRadius: CGFloat = 16
    /// A popover's frame is its window, which leaves room round the bubble
    /// for the drop shadow (and the arrow, which sits over the main window).
    /// Measured, like the radii.
    private static let popoverShadowInset: CGFloat = 14

    /// The colours `scripts/store-screenshots.sh` pads the Mac shots with
    /// (E9EEF3 and 2A2E33), so what's painted here and what's padded there are
    /// one field.
    private static func padColor(isDark: Bool) -> CGColor {
        isDark
            ? CGColor(srgbRed: 0x2A / 255, green: 0x2E / 255, blue: 0x33 / 255, alpha: 1)
            : CGColor(srgbRed: 0xE9 / 255, green: 0xEE / 255, blue: 0xF3 / 255, alpha: 1)
    }

    /// A window, plus an open popover if given, cut out of a full-screen shot.
    ///
    /// Not `XCUIElement.screenshot()`: that copies a rectangle, so the
    /// window's rounded corners came with whatever was behind them (another
    /// window's text, the desktop), and a popover hanging past the window's
    /// edge was cut off at it. This crops the screen to the window and popover
    /// together and paints everything outside their rounded outlines with the
    /// padding colour.
    @MainActor
    private static func windowShot(_ window: XCUIElement, popover: XCUIElement?, isDark: Bool) -> Data? {
        let screen = XCUIScreen.main.screenshot().image
        guard let source = screen.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // Pixels per point. Not from `screen.size`: XCTest's image reports its
        // size in pixels, so that ratio is always 1. `XCUIScreen.main` is the
        // menu-bar display, which is `NSScreen.screens[0]`.
        guard let display = NSScreen.screens.first else { return nil }
        let scale = CGFloat(source.width) / display.frame.width

        var parts = [(frame: window.frame, radius: windowCornerRadius)]
        if let popover, popover.exists {
            parts.append((popover.frame.insetBy(dx: popoverShadowInset, dy: popoverShadowInset), popoverCornerRadius))
        }
        let bounds = parts.map(\.frame).reduce(parts[0].frame) { $0.union($1) }.integral
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)

        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: source.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.setFillColor(padColor(isDark: isDark))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Element frames are in points from the screen's top left; the context
        // is in pixels from its bottom left.
        func pixels(_ rect: CGRect) -> CGRect {
            CGRect(
                x: (rect.minX - bounds.minX) * scale,
                y: CGFloat(height) - (rect.maxY - bounds.minY) * scale,
                width: rect.width * scale,
                height: rect.height * scale
            )
        }
        let outline = CGMutablePath()
        for part in parts {
            let radius = part.radius * scale
            outline.addRoundedRect(in: pixels(part.frame), cornerWidth: radius, cornerHeight: radius)
        }
        context.addPath(outline)
        context.clip()
        context.draw(source, in: CGRect(
            x: -bounds.minX * scale,
            y: CGFloat(height) + bounds.minY * scale - CGFloat(source.height),
            width: CGFloat(source.width),
            height: CGFloat(source.height)
        ))

        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
    #endif

    /// Sheets, pushes and the theme animate, and nothing in the accessibility
    /// tree says when they've finished. A screenshot isn't an assertion, so a
    /// plain pause is the honest tool here (Pondscroll).
    private func settle() {
        Thread.sleep(forTimeInterval: 2)
    }
}
