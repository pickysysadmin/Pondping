//
//  LinkTests.swift
//  PondpingUITests
//

import XCTest
#if os(iOS)
import UIKit
#endif

/// Topic links (#14): an `ntfy://` link opened from outside the app, and a
/// link pasted into Subscribe. Every path ends with the reader confirming;
/// none subscribes on its own. The fixture's self-hosted server is
/// `https://ntfy.pond.example:8443`.
nonisolated final class LinkTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    // THREAT-MODEL I22
    /// A topic that isn't subscribed opens Subscribe, filled in, and only the
    /// Subscribe button adds it.
    @MainActor
    func testLinkFillsInSubscribe() throws {
        let app = UITest.launch()
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10))

        UITest.open(try XCTUnwrap(URL(string: "ntfy://ntfy.pond.example:8443/linked-9q?display=From+a+Link")), in: app)

        let topic = UITest.element("subscribe.topic", in: app)
        XCTAssertTrue(UITest.waitForText("linked-9q", of: topic), "the link's topic is filled in")
        XCTAssertTrue(UITest.waitForText("From a Link", of: UITest.element("subscribe.displayName", in: app)),
                      "and its display name, with + as a space")
        XCTAssertFalse(UITest.element("sidebar.topic.linked-9q", in: app).exists, "nothing is subscribed before the reader confirms")

        UITest.element("subscribe.submit", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("sidebar.topic.linked-9q", in: app).waitForExistence(timeout: 10),
                      "Subscribe adds the topic")
    }

    /// A topic already in the sidebar opens, with no sheet.
    @MainActor
    func testLinkToSubscribedTopicOpensIt() throws {
        let app = UITest.launch()
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10))

        UITest.open(try XCTUnwrap(URL(string: "ntfy://ntfy.pond.example:8443/\(UITest.Fixture.renamedTopic)")), in: app)

        XCTAssertTrue(UITest.waitForPane2(title: UITest.Fixture.renamedTitle, in: app), "the subscribed topic opens")
        XCTAssertFalse(UITest.element("subscribe.topic", in: app).exists, "no sheet for a topic that's already there")
    }

    // THREAT-MODEL I22
    /// A server that isn't added goes to Add Server first, with the address
    /// filled in, then on to Subscribe with the topic.
    @MainActor
    func testLinkToNewServerAddsItFirst() throws {
        let app = UITest.launch()
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10))

        UITest.open(try XCTUnwrap(URL(string: "ntfy://ntfy.example.com/fresh-7k")), in: app)

        XCTAssertTrue(UITest.element("addServer.linkNote", in: app).waitForExistence(timeout: 10),
                      "Add Server says why it's there")
        XCTAssertTrue(UITest.waitForText("https://ntfy.example.com", of: UITest.element("addServer.address", in: app)),
                      "the link's server is filled in")
        UITest.element("addServer.add", in: app).tapOrClick()

        let topic = UITest.element("subscribe.topic", in: app)
        XCTAssertTrue(UITest.waitForText("fresh-7k", of: topic), "Add goes on to Subscribe, with the topic filled in")
        XCTAssertFalse(UITest.element("pushSetup.done", in: app).exists, "Instant Push is skipped on the link path")
        UITest.element("subscribe.submit", in: app).tapOrClick()

        // Scrolled to: the new server's section is the third, and since #17's
        // 44-point header buttons it starts below an iPhone's fold, where a
        // lazy list hasn't made the row yet.
        UITest.showSidebar(in: app)
        _ = UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10)
        XCTAssertTrue(UITest.scrollTo("sidebar.topic.fresh-7k", in: app),
                      "the topic appears under its new server")
    }

    // THREAT-MODEL G5
    /// X-fbc5a0268c: a link's host that begins like the reader's server and
    /// ends in someone else's domain (#121). The address field shows only its
    /// beginning, so the end must be on screen above the sign-in, at the
    /// largest text size too.
    @MainActor
    func testALongHostInALinkShowsItsEnd() throws {
        let filler = String(repeating: "w", count: 50)
        let host = "ntfy.pond.example.\(filler).\(filler).\(filler).evil.example"
        for size in [[], UITest.largestTextSize] {
            let app = UITest.launch(extra: size)
            XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10))
            UITest.open(try XCTUnwrap(URL(string: "ntfy://\(host)/fresh-7k")), in: app)

            XCTAssertTrue(UITest.element("addServer.linkNote", in: app).waitForExistence(timeout: 10))
            let destination = UITest.element("addServer.destination", in: app)
            XCTAssertTrue(UITest.scrollTo("addServer.destination", in: app), "Add Server says where the link goes")
            XCTAssertTrue(destination.text.hasPrefix("Connects to …w") && destination.text.hasSuffix(".evil.example"), destination.text)
            // Whole, on one screen, however it was scrolled to.
            let screen = app.windows.firstMatch.frame
            for _ in 0..<3 where destination.frame.maxY > screen.maxY { UITest.scroll(app, towardsEnd: true) }
            XCTAssertTrue(screen.contains(destination.frame), "\(destination.frame) in \(screen)")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = size.isEmpty ? "add-server-long-host" : "add-server-long-host-largest-text"
            shot.lifetime = .keepAlways
            add(shot)
            // A lazy form drops a row that's scrolled away, so its place is
            // compared only while both are there.
            let signIn = UITest.element("addServer.auth", in: app)
            XCTAssertTrue(UITest.scrollTo("addServer.auth", in: app))
            if destination.exists {
                XCTAssertLessThanOrEqual(destination.frame.maxY, signIn.frame.minY, "it's read before the sign-in")
            }
            app.terminate()
        }
    }

    #if os(iOS)
    /// Paste in Subscribe fills in a topic on a server that's added, and
    /// explains a link it can't use.
    @MainActor
    func testPasteLinkInSubscribe() {
        let app = UITest.launch()
        let add = UITest.element("sidebar.add", in: app)
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tapOrClick()
        UITest.element("sidebar.subscribe", in: app).tapOrClick()

        let paste = UITest.element("subscribe.paste", in: app)
        XCTAssertTrue(paste.waitForExistence(timeout: 5))

        UIPasteboard.general.string = "https://ntfy.pond.example:8443/not/a-topic"
        paste.tapOrClick()
        XCTAssertTrue(UITest.element("subscribe.pasteError", in: app).waitForExistence(timeout: 5),
                      "a link that isn't one topic is explained")

        UIPasteboard.general.string = "ntfy://ntfy.pond.example:8443/pasted-4m?display=Pasted"
        paste.tapOrClick()
        XCTAssertTrue(UITest.waitForText("pasted-4m", of: UITest.element("subscribe.topic", in: app)))
        XCTAssertTrue(UITest.waitForText("Pasted", of: UITest.element("subscribe.displayName", in: app)))
        XCTAssertFalse(UITest.element("subscribe.pasteError", in: app).exists, "a good paste clears the error")
        UITest.element("subscribe.cancel", in: app).tapOrClick()
    }
    #endif
}
