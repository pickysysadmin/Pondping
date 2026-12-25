//
//  LinkTests.swift
//  PondpingUITests
//

import XCTest
#if os(macOS)
import AppKit
#endif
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

    #if os(macOS)
    // THREAT-MODEL I22
    /// A message's own link opens Subscribe over it, and the second click of
    /// a double click on the link mustn't press **Subscribe** (#135).
    @MainActor
    func testAQuickDoubleClickOnALinkSubscribesToNothing() throws {
        try doubleClick(link: "ntfy://ntfy.pond.example:8443/linked-9q", under: "subscribe.submit",
                        cancel: "subscribe.cancel", pressed: "sidebar.topic.linked-9q")
    }

    // THREAT-MODEL I22
    /// The same for **Add**, which contacts a server the publisher chose
    /// (#135). Add goes on to Subscribe, so its topic field shows it ran.
    @MainActor
    func testAQuickDoubleClickOnALinkAddsNoServer() throws {
        try doubleClick(link: "ntfy://ntfy.example.com/fresh-7k", under: "addServer.add",
                        cancel: "addServer.cancel", pressed: "subscribe.topic")
    }

    /// Double clicks a message's action that opens `link`, moved under where
    /// the sheet's `button` comes to rest, with several gaps. `pressed` is
    /// what shows only once the button has run.
    ///
    /// The clicks are real, as in
    /// `MessageFlowTests.testAQuickDoubleClickOnAnActionSendsNothing`, so it
    /// needs someone at the Mac and Accessibility permission. The link goes
    /// through Launch Services, as a reader's does.
    @MainActor
    private func doubleClick(link: String, under button: String, cancel: String, pressed: String) throws {
        var app = try linkDetail(link, lines: 0)
        let first = UITest.element("detail.action.0", in: app).frame
        UITest.element("detail.action.0", in: app).click()
        XCTAssertTrue(UITest.element(button, in: app).waitForExistence(timeout: 10))
        sleep(1)
        let target = UITest.element(button, in: app).frame
        app.terminate()
        app = try linkDetail(link, lines: 10)
        let lineHeight = (UITest.element("detail.action.0", in: app).frame.minY - first.minY) / 10
        XCTAssertGreaterThan(lineHeight, 0, "the lines should move the action down")
        app.terminate()

        let lines = max(0, Int(((target.midY - first.midY) / lineHeight).rounded()))
        app = try linkDetail(link, lines: lines)
        let action = UITest.element("detail.action.0", in: app).frame
        let overlap = action.intersection(target)
        XCTAssertTrue(overlap.width > 4 && overlap.height > 4, "the action \(action) should be under \(button) \(target)")
        let point = CGPoint(x: overlap.midX, y: overlap.midY)

        var ran: [Double] = []
        for gap in [0, 0.03, 0.08, 0.12, 0.16, 0.2, 0.25, 0.3, 0.4, 0.5] {
            UITest.click(at: point, state: 1)
            usleep(useconds_t(gap * 1_000_000))
            UITest.click(at: point, state: 2)
            if UITest.element(pressed, in: app).waitForExistence(timeout: 3) {
                ran.append(gap)
                app.terminate()
                app = try linkDetail(link, lines: lines)
                continue
            }
            XCTAssertTrue(UITest.element(cancel, in: app).waitForExistence(timeout: 5),
                          "no sheet: give PondpingUITests-Runner Accessibility permission in System Settings")
            UITest.element(cancel, in: app).click()
            XCTAssertTrue(UITest.element(button, in: app).waitForNonExistence(timeout: 5))
        }
        XCTAssertEqual(ran, [], "double clicks with these gaps, in seconds, pressed \(button)")

        // The control: the same click, once the sheet has settled, does press it.
        UITest.click(at: point, state: 1)
        XCTAssertTrue(UITest.element(button, in: app).waitForExistence(timeout: 5))
        sleep(2)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "link-sheet-over-its-action-\(button)"
        shot.lifetime = .keepAlways
        add(shot)
        UITest.click(at: point, state: 1)
        XCTAssertTrue(UITest.element(pressed, in: app).waitForExistence(timeout: 5),
                      "the click at \(point) doesn't reach \(button)")
    }

    /// The message whose only action opens `link`, open, with `lines` blank
    /// lines above it. Fails unless the link would come back to this build: a
    /// Mac used for development knows many copies (#36), and another one would
    /// run on the reader's own data.
    @MainActor
    private func linkDetail(_ link: String, lines: Int) throws -> XCUIApplication {
        let app = UITest.launch(extra: [UITest.actionLines, String(lines), UITest.viewAction, link])
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: UITest.bundleIdentifier)
        let opener = NSWorkspace.shared.urlForApplication(toOpen: try XCTUnwrap(URL(string: link)))
        XCTAssertEqual(running.map { $0.bundleURL?.resolvingSymlinksInPath().path },
                       [opener?.resolvingSymlinksInPath().path], "ntfy:// links should open in the one running Pondping")
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertTrue(UITest.element("detail.action.0", in: app).waitForExistence(timeout: 10))
        return app
    }
    #endif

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

    // THREAT-MODEL G5
    /// F-ff82fd4c76: an IPv6 address isn't cut, so the longest one there is has
    /// to fit on the screen at the largest text size (#137).
    @MainActor
    func testTheLongestIPv6AddressInALinkShowsWhole() throws {
        let host = "[fe80:0000:0000:0000:0000:0000:255.255.255.255%25wwwwwwwwwwwwwww]"
        let app = UITest.launch(extra: UITest.largestTextSize)
        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 10))
        UITest.open(try XCTUnwrap(URL(string: "ntfy://\(host):65535/fresh-7k")), in: app)

        XCTAssertTrue(UITest.element("addServer.linkNote", in: app).waitForExistence(timeout: 10))
        let destination = UITest.element("addServer.destination", in: app)
        XCTAssertTrue(UITest.scrollTo("addServer.destination", in: app), "Add Server says where the link goes")
        XCTAssertTrue(destination.text.hasSuffix("\(host):65535"), destination.text)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "add-server-longest-ipv6-largest-text"
        shot.lifetime = .keepAlways
        add(shot)
        // By height, because a swipe can carry it past the top. What's left
        // for it is the window less the bar with Cancel, which the Mac puts at
        // the bottom.
        let window = app.windows.firstMatch.frame
        let cancel = app.buttons["Cancel"].firstMatch.frame
        #if os(macOS)
        let room = cancel.minY - window.minY
        #else
        let room = window.maxY - cancel.maxY
        #endif
        XCTAssertGreaterThan(destination.frame.height, 0)
        XCTAssertLessThan(destination.frame.height, room, "\(destination.frame) with \(room) pt to show it in")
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
