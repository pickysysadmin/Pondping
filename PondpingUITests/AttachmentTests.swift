//
//  AttachmentTests.swift
//  PondpingUITests
//

import XCTest

/// #10's attachment states in the detail, from the fixture's cases
/// (`UITestFixture.downloadedAttachmentID` and its neighbours). Offline, as
/// every seeded run is, so nothing is fetched: the downloaded image was
/// written by the fixture.
nonisolated final class AttachmentTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func open(_ ntfyID: String) -> XCUIApplication {
        let app = UITest.launch(extra: [UITest.Fixture.deepLinkArgument, ntfyID])
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 20), "the detail should open")
        XCTAssertTrue(UITest.scrollTo("detail.attachment", in: app), "the attachment should be in the detail")
        return app
    }

    @MainActor
    private func status(in app: XCUIApplication) -> String {
        let status = UITest.element("detail.attachment.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        // `text`, not `label`: on the Mac the status's words are its value
        // and the label is empty, which failed all three tests there (#75).
        return status.text
    }

    /// The acceptance case: the server's copy expired a minute after the
    /// message was sent, and the image still shows from the local copy.
    @MainActor
    func testDownloadedAttachmentOutlivesTheServer() {
        let app = open("fx0m3")
        XCTAssertTrue(UITest.element("detail.attachment.image", in: app).waitForExistence(timeout: 10),
                      "the local image should be drawn inline")
        XCTAssertEqual(status(in: app), "Kept on this device. The server's copy has expired.")
        XCTAssertTrue(UITest.element("detail.attachment.share", in: app).exists)
        XCTAssertFalse(UITest.element("detail.attachment.download", in: app).exists)
    }

    @MainActor
    func testExpiredWithoutLocalCopySaysExpired() {
        let app = open("fx0m15")
        XCTAssertTrue(status(in: app).hasPrefix("Expired."))
        XCTAssertFalse(UITest.element("detail.attachment.download", in: app).exists,
                       "a file the server no longer has can't be downloaded")
        XCTAssertFalse(UITest.element("detail.attachment.image", in: app).exists)
    }

    /// An external link names its host and waits for a tap. The tap runs the
    /// real path, which an offline run fails, so it ends on Try Again, still
    /// naming the host (#57).
    @MainActor
    func testExternalLinkWaitsForATap() {
        let app = open("fx1m3")
        XCTAssertTrue(status(in: app).contains("files.elsewhere.example"), "the host should be named before anything is sent")

        let download = UITest.element("detail.attachment.download", in: app)
        XCTAssertTrue(download.waitForExistence(timeout: 5))
        XCTAssertEqual(download.label, "Download")
        download.tapOrClick()

        let retry = app.buttons["detail.attachment.download"].firstMatch
        let predicate = NSPredicate(format: "label == %@", "Try Again")
        let became = XCTNSPredicateExpectation(predicate: predicate, object: retry)
        XCTAssertEqual(XCTWaiter().wait(for: [became], timeout: 10), .completed, "an offline fetch should fail and offer Try Again")
        XCTAssertTrue(status(in: app).contains("files.elsewhere.example"), "the host should still be named after the tap (#57)")
    }

    /// A long message that came as a text file is drawn like a message, not
    /// shown with its markdown escapes (#147).
    @MainActor
    func testMarkdownFileOpensDrawn() {
        let app = open("fx0m9")
        UITest.element("detail.attachment.open", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("attachmentText.done", in: app).waitForExistence(timeout: 10),
                      "Open should show Pondping's own page, not Quick Look")
        let words = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "The *north* sluice is open.", "The *north* sluice is open.")
        XCTAssertTrue(app.staticTexts.matching(words).firstMatch.waitForExistence(timeout: 5),
                      "the text should have no backslashes")
        UITest.element("attachmentText.done", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("detail.attachment", in: app).waitForExistence(timeout: 5))
    }
}
