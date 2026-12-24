//
//  MessageFlowTests.swift
//  PondpingUITests
//

import XCTest

/// Pane 2 on the seeded fixture (#7): open a message, mark all read, and
/// toggle the unread filter.
nonisolated final class MessageFlowTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// The publisher chose the request, so the reader sees where it goes
    /// before anything is sent (#7, #108). The status line is set as soon as
    /// a send starts, and stays, so without one nothing was sent.
    @MainActor
    func testAnHTTPActionAsksBeforeSending() {
        let app = UITest.launch()
        let topic = UITest.Fixture.renamedTopic
        XCTAssertTrue(UITest.select("sidebar.topic.\(topic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.scrollTo("detail.action.1", in: app), "the http action should be in the detail")

        UITest.element("detail.action.1", in: app).tapOrClick()

        let status = UITest.element("detail.action.status", in: app)
        XCTAssertFalse(status.waitForExistence(timeout: 3), "the tap alone sent the request")
        XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForExistence(timeout: 5),
                      "the action should ask first")
        XCTAssertFalse(status.exists)

        #if os(macOS)
        // Return isn't Send, and Escape is Cancel.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(status.waitForExistence(timeout: 2), "Return sent the request")
        attach(app, "http-confirmation-mac")
        app.typeKey(.escape, modifierFlags: [])
        #else
        UITest.element("detail.action.cancel", in: app).tapOrClick()
        #endif
        XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForNonExistence(timeout: 5))
        XCTAssertFalse(status.waitForExistence(timeout: 2), "cancelling sends nothing")
    }

    #if os(macOS)
    // THREAT-MODEL I19
    /// The second click of a double click on an action mustn't press **Send
    /// Request** as the sheet arrives (#129). The action is moved under where
    /// the button will be, then double clicked with several gaps.
    ///
    /// **Mac only.** iOS drops touches until a sheet has arrived, which was
    /// measured with gaps XCTest has no public call for (note 56). On the Mac
    /// the clicks are real ones, posted to the system, so the test runner
    /// needs Accessibility permission; without it no sheet opens. A gap of
    /// more than half a second is past a quick double click.
    @MainActor
    func testAQuickDoubleClickOnAnActionSendsNothing() {
        // Where Send Request is once the sheet has arrived, and where the
        // action is with nothing above it and with ten lines.
        var app = actionDetail(lines: 0)
        let first = UITest.element("detail.action.1", in: app).frame
        UITest.element("detail.action.1", in: app).click()
        XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForExistence(timeout: 5))
        sleep(1)
        let target = UITest.element("detail.action.confirm", in: app).frame
        app.terminate()
        app = actionDetail(lines: 10)
        let lineHeight = (UITest.element("detail.action.1", in: app).frame.minY - first.minY) / 10
        XCTAssertGreaterThan(lineHeight, 0, "the lines should move the action down")
        app.terminate()

        let lines = max(0, Int(((target.midY - first.midY) / lineHeight).rounded()))
        app = actionDetail(lines: lines)
        let action = UITest.element("detail.action.1", in: app)
        let send = UITest.element("detail.action.confirm", in: app)
        let cancel = UITest.element("detail.action.cancel", in: app)
        let status = UITest.element("detail.action.status", in: app)
        let overlap = action.frame.intersection(target)
        XCTAssertTrue(overlap.width > 4 && overlap.height > 4,
                      "the action \(action.frame) should be under Send Request \(target)")
        let point = CGPoint(x: overlap.midX, y: overlap.midY)
        attach(app, "double-click-action-under-send")

        // Every gap runs, so one run shows the whole range. The status is
        // looked for before the sheet, which has closed if a click sent.
        var sent: [Double] = []
        for gap in [0, 0.03, 0.08, 0.12, 0.16, 0.2, 0.25, 0.3, 0.4, 0.5] {
            click(at: point, state: 1)
            usleep(useconds_t(gap * 1_000_000))
            click(at: point, state: 2)
            if status.waitForExistence(timeout: 2) {
                sent.append(gap)
                // The status stays, so the next gap needs a fresh page.
                app.terminate()
                app = actionDetail(lines: lines)
                continue
            }
            XCTAssertTrue(cancel.waitForExistence(timeout: 5),
                          "no sheet: give PondpingUITests-Runner Accessibility permission in System Settings")
            XCTAssertTrue(send.exists, "a \(gap) s gap")
            cancel.click()
            XCTAssertTrue(send.waitForNonExistence(timeout: 5))
        }
        XCTAssertEqual(sent, [], "double clicks with these gaps, in seconds, sent the request")

        // The control: the same click, once the sheet has arrived, does send.
        // Without this, clicks that miss would pass everything above.
        click(at: point, state: 1)
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        sleep(2)
        click(at: point, state: 1)
        XCTAssertTrue(status.waitForExistence(timeout: 5), "the click at \(point) doesn't reach Send Request")
    }

    /// The message with the `http` actions, open, with `lines` blank lines
    /// above its buttons.
    @MainActor
    private func actionDetail(lines: Int) -> XCUIApplication {
        let app = UITest.launch(extra: [UITest.actionLines, String(lines)])
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertTrue(UITest.element("detail.action.1", in: app).waitForExistence(timeout: 10))
        return app
    }

    /// One real click, in screen points from the top left. `state` is 2 for
    /// the second click of a double click.
    @MainActor
    private func click(at point: CGPoint, state: Int64) {
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: state)
            event?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }
    #endif

    /// The fixture's label has 60 line breaks in it. As a system dialog's
    /// title, with only its bidi characters removed, it pushed the host out of
    /// view and left Send Request on screen (#115). At the largest text size,
    /// where even a cleaned label of full length did.
    @MainActor
    func testALabelCannotHideTheHostInTheConfirmation() {
        let app = confirmation(of: 1, size: UITest.largestTextSize)

        let label = UITest.element("httpAction.label", in: app)
        XCTAssertTrue(label.waitForExistence(timeout: 5), "the confirmation should show the label")
        XCTAssertTrue(label.text.contains("Restart") && label.text.hasSuffix("the pond"), label.text)
        let destination = UITest.element("httpAction.destination", in: app)
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        XCTAssertTrue(destination.text.hasSuffix("request to, pond.example"), destination.text)
        XCTAssertLessThan(label.frame.minY, destination.frame.minY, "the publisher's words come first")
        assertTheDestinationShowsWithTheButton(in: app)
        attach(app, "http-confirmation-hostile-label")
    }

    // THREAT-MODEL I19
    /// F-cce0d298c3, F-0b6e4b9cc9: a host that begins like the reader's and
    /// ends in someone else's, with `http`, a port and a long path (#122). At
    /// the default size and the largest, upright and on its side, the end of
    /// the destination is on screen whenever Send Request can be tapped.
    @MainActor
    func testALongHostInTheConfirmationShowsItsEnd() {
        for size in [[], UITest.largestTextSize] {
            let app = confirmation(of: 2, size: size)
            let name = size.isEmpty ? "http-confirmation-long-host" : "http-confirmation-long-host-largest-text"

            let destination = UITest.element("httpAction.destination", in: app)
            XCTAssertTrue(destination.waitForExistence(timeout: 5))
            XCTAssertTrue(destination.text.contains("request to, http://…") && destination.text.hasSuffix(".evil.example:65535"),
                          "the confirmation should end the host and give the port: \(destination.text)")
            let path = UITest.element("httpAction.path", in: app)
            XCTAssertTrue(path.text.contains("/api/") && path.text.contains("…") && path.text.contains("?then=open-the-garage"),
                          "the confirmation should show the path, cut in the middle: \(path.text)")
            attach(app, name)
            assertTheDestinationShowsWithTheButton(in: app)
            assertAScrollFromTheButtonSendsNothing(in: app)
            attach(app, name + "-at-the-button")

            #if os(iOS)
            XCUIDevice.shared.orientation = .landscapeLeft
            defer { XCUIDevice.shared.orientation = .portrait }
            // Back to the top, so the scroll is walked again on its side.
            let window = app.windows.firstMatch
            // By frame: asking whether a label that's scrolled away is
            // hittable can fail the test by itself.
            let bar = UITest.element("detail.action.cancel", in: app)
            for _ in 0..<8 where path.frame.minY < bar.frame.maxY { window.swipeDown(velocity: .slow) }
            XCTAssertGreaterThanOrEqual(path.frame.minY, bar.frame.maxY, "the sheet should still be up and at its top")
            assertTheDestinationShowsWithTheButton(in: app)
            assertAScrollFromTheButtonSendsNothing(in: app)
            attach(app, name + "-landscape")
            XCUIDevice.shared.orientation = .portrait
            #endif

            // And a still tap does send. `.example` never resolves, and
            // this one is plain http, so nothing leaves the device.
            UITest.element("detail.action.confirm", in: app).tapOrClick()
            XCTAssertTrue(UITest.element("detail.action.confirm", in: app).waitForNonExistence(timeout: 5))
            XCTAssertTrue(UITest.element("detail.action.status", in: app).waitForExistence(timeout: 10))
            app.terminate()
        }
    }

    /// A finger that rests on Send Request, slides to scroll and lifts isn't
    /// a tap, though it counted as one before the sheet looked at its own
    /// scroll (#122). On the Mac a drag doesn't scroll, so there's nothing to
    /// check.
    @MainActor
    private func assertAScrollFromTheButtonSendsNothing(
        in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        #if os(iOS)
        let send = UITest.element("detail.action.confirm", in: app)
        for (hold, slide) in [(0.1, -60.0), (0.5, -30.0), (0.5, -100.0)] {
            let start = send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: hold, thenDragTo: start.withOffset(CGVector(dx: 0, dy: slide)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
            XCTAssertFalse(send.waitForNonExistence(timeout: 1.5),
                           "a \(slide) pt slide after \(hold) s sent the request", file: file, line: line)
        }
        #endif
    }

    /// Scrolls the sheet in small steps down to its end, and at every stop
    /// where Send Request can be tapped, checks that the last lines of the
    /// destination are on screen, above the button.
    @MainActor
    private func assertTheDestinationShowsWithTheButton(
        in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        let send = UITest.element("detail.action.confirm", in: app)
        let destination = UITest.element("httpAction.destination", in: app)
        let cancel = UITest.element("detail.action.cancel", in: app)
        XCTAssertTrue(send.waitForExistence(timeout: 5), file: file, line: line)
        var tappableStops = 0
        var lastFrame = CGRect.null
        for _ in 0..<40 {
            if send.isHittable {
                tappableStops += 1
                let window = app.windows.firstMatch.frame
                // Where the sheet's scroll starts: under the bar with Cancel,
                // which the Mac puts at the bottom instead.
                #if os(macOS)
                let top = app.sheets.firstMatch.scrollViews.firstMatch.frame.minY
                #else
                let top = cancel.frame.maxY
                #endif
                let button = send.frame
                let frame = destination.frame
                XCTAssertTrue(cancel.isHittable, "Cancel stays in reach", file: file, line: line)
                // The last two lines: the host's end, and a port that may
                // have wrapped below it. A line is shorter than the button.
                let lines = min(frame.height, 2 * button.height)
                XCTAssertGreaterThanOrEqual(frame.maxY - lines, top, "\(frame) under \(top), button \(button)", file: file, line: line)
                XCTAssertLessThanOrEqual(frame.maxY, button.minY, "it's above the button", file: file, line: line)
                XCTAssertLessThanOrEqual(frame.maxY, window.maxY, file: file, line: line)
                XCTAssertGreaterThanOrEqual(frame.minX, window.minX, file: file, line: line)
                XCTAssertLessThanOrEqual(frame.maxX, window.maxX, file: file, line: line)
            }
            // At the end once a drag no longer moves it.
            if send.frame == lastFrame { break }
            lastFrame = send.frame
            #if os(macOS)
            app.sheets.firstMatch.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -60)
            #else
            let window = app.windows.firstMatch
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
            #endif
        }
        XCTAssertGreaterThan(tappableStops, 0, "Send Request should be reachable by scrolling", file: file, line: line)
        XCTAssertTrue(send.isHittable, "and tappable at the end", file: file, line: line)
    }

    /// Launches, opens the fixture's message with `http` actions, and taps
    /// the action at `index`.
    @MainActor
    private func confirmation(of index: Int, size: [String]) -> XCUIApplication {
        let app = UITest.launch(extra: size)
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        XCTAssertTrue(UITest.scrollTo("messages.row.\(UITest.Fixture.httpActionMessage)", in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        // At the largest size its middle can be under the iPad's bottom bar,
        // which takes the tap.
        if row.frame.midY > app.windows.firstMatch.frame.maxY * 0.85 { UITest.scroll(app, towardsEnd: true) }
        row.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.scrollTo("detail.action.\(index)", in: app), "the http action should be in the detail")
        UITest.element("detail.action.\(index)", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("detail.action.cancel", in: app).waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        // The whole screen on iOS: the app's own screenshot is cropped in
        // landscape. Not on the Mac, where it'd hold everything else open.
        #if os(macOS)
        let shot = XCTAttachment(screenshot: app.screenshot())
        #else
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        #endif
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// #7's acceptance test.
    @MainActor
    func testOpenAMessageThenMarkAllReadAndToggleTheFilter() {
        let app = UITest.launch()
        let topic = UITest.Fixture.renamedTopic
        XCTAssertTrue(UITest.select("sidebar.topic.\(topic)", expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let subtitle = UITest.element("messages.subtitle", in: app)
        XCTAssertEqual(subtitle.text, "\(UITest.Fixture.renamedUnread) unread")

        // Open the newest message, a markdown one, and check it renders.
        let newest = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        newest.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10), "the detail should open")
        XCTAssertTrue(UITest.element("detail.body", in: app).waitForExistence(timeout: 5))

        // Opening marked it read, and on the way back it's still listed
        // under Unread as the sticky message.
        XCTAssertTrue(UITest.goBack(in: app), "Back should close the detail")
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.renamedUnread - 1) unread", of: subtitle))
        XCTAssertTrue(newest.waitForExistence(timeout: 5), "the message just read stays visible")

        // All, then back to Unread.
        let all = UITest.filterSegment("All", in: app)
        all.tapOrClick()
        XCTAssertTrue(UITest.isChosen(all))
        UITest.filterSegment("Unread", in: app).tapOrClick()
        XCTAssertTrue(UITest.isChosen(UITest.filterSegment("Unread", in: app)))

        // Mark all read, through the confirmation.
        UITest.element("messages.bar.markAllRead", in: app).tapOrClick()
        let confirm = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Mark ' AND label ENDSWITH 'as Read'")
        ).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "mark all read should ask first")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "mark-all-confirmation"
        attachment.lifetime = .keepAlways
        add(attachment)
        #if !os(macOS)
        // Anchored on the bar's button, not mid-screen on the first row
        // (#35). The Mac centres it over the window instead.
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(confirm.frame.midY, window.midY,
                             "the confirmation should sit by the bottom bar's button, not mid-screen")
        #endif
        confirm.tapOrClick()
        XCTAssertTrue(UITest.waitForText("0 unread", of: subtitle))
        XCTAssertTrue(UITest.element("messages.empty", in: app).waitForExistence(timeout: 5),
                      "Unread is empty once everything is read")

        // All still has every message.
        all.tapOrClick()
        XCTAssertTrue(UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(UITest.element("messages.empty", in: app).exists)
    }
}
