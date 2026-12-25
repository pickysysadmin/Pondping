//
//  SettingsTests.swift
//  PondpingUITests
//

import XCTest

/// The settings sheet and the text options (#9): every section is there,
/// font changes apply live, and choices survive a relaunch.
nonisolated final class SettingsTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// #9's "UI test of the settings sheet": each section's controls, the
    /// fixture's servers, and the Acknowledgements credit to ntfy-ios.
    @MainActor
    func testSettingsShowsEverySection() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")

        for identifier in [
            "settings.server.ntfy.sh",
            "settings.servers.add",
            "settings.appearance.theme",
            "type.list.size",
            "type.body.size",
            "settings.messageOrder",
            "settings.reading.marksReadOnOpen",
            "settings.reading.rendersMarkdown",
            "settings.reading.syncsReadState",
            "settings.notifications.status",
            "settings.storage.attachmentPolicy",
            "settings.storage.sizeLimit",
            "settings.about.version",
            "settings.about.built",
            "settings.about.feedback",
            // Not tapped: they would leave the app for the browser (#77, #78).
            "settings.about.website",
            "settings.about.privacy",
            "settings.about.acknowledgements",
        ] {
            XCTAssertTrue(UITest.scrollTo(identifier, in: app), "\(identifier) should be in Settings")
            if identifier == "settings.reading.syncsReadState" {
                XCTAssertTrue(UITest.isOn(identifier, in: app), "read sync is on by default (#28)")
            }
        }

        // A dash would mean the "Stamp Build Date" phase didn't run (#61).
        // `text`: on the Mac a `Text`'s words are its value, not its label (#75).
        let built = UITest.element("settings.about.built", in: app).text
        XCTAssertNotNil(built.firstMatch(of: /\d{4}-\d{2}-\d{2} \d{2}:\d{2}/),
                        "Built should show the build's date and time, not \(built)")

        // The address stays readable for anyone with no mail app set up (#76).
        let feedback = UITest.element("settings.about.feedback", in: app)
        XCTAssertTrue(UITest.scrollTo("settings.about.feedback", in: app))
        XCTAssertTrue("\(feedback.label) \(feedback.text)".contains("eric@pickysysadmin.ca"),
                      "Send Feedback should show the address, not \(feedback.label) / \(feedback.text)")

        UITest.element("settings.about.acknowledgements", in: app).tapOrClick()
        XCTAssertTrue(UITest.element("acknowledgements.ntfy-ios", in: app).waitForExistence(timeout: 10),
                      "Acknowledgements should credit ntfy-ios")
        app.buttons["acknowledgements.done"].firstMatch.tapOrClick()
        XCTAssertTrue(UITest.element("acknowledgements.root", in: app).waitForNonExistence(timeout: 10))
        XCTAssertTrue(UITest.closeSettings(in: app), "Settings should close")
    }

    /// A slow catch-up is a line in the server's row, read as text with the
    /// units in full (#111). The other server has none.
    @MainActor
    func testSlowServerSaysSo() {
        let app = UITest.launch(extra: ["-PondpingUITestFixtureSlow"])
        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")
        let slow = UITest.element("settings.server.ntfy.pond.example:8443", in: app)
        XCTAssertTrue(slow.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.waitForText(containing: "Slow to respond: last catch-up took 48 seconds", of: slow), slow.text)
        XCTAssertFalse(UITest.element("settings.server.ntfy.sh", in: app).text.contains("Slow"))

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Usage by Topic is its own page (#63): the Usage section's row pushes
    /// it, it lists the fixture's topics, and Back returns to Settings.
    @MainActor
    func testUsageByTopicIsItsOwnPage() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app), "Settings should open")
        XCTAssertFalse(UITest.element("settings.usage.topic.\(UITest.Fixture.renamedTitle)", in: app).exists,
                       "the topics shouldn't be listed in Settings itself")

        XCTAssertTrue(UITest.openUsageByTopic(in: app), "the Usage by Topic row should open its page")
        let row = UITest.element("settings.usage.topic.\(UITest.Fixture.renamedTitle)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the page should list \(UITest.Fixture.renamedTitle)")
        XCTAssertTrue(row.text.contains("messages"), row.text)
        // The address as it is: the page draws it with an invisible break
        // before the port, which VoiceOver mustn't get (#134).
        XCTAssertTrue(row.text.contains("\(UITest.Fixture.renamedTitle), ntfy.pond.example:8443, "), row.text)

        XCTAssertTrue(UITest.leaveUsageByTopic(in: app), "Back should return to Settings")
        XCTAssertTrue(UITest.element("settings.usage.byTopic", in: app).exists)
        XCTAssertTrue(UITest.closeSettings(in: app), "Settings should close")
    }

    /// The list's "AA" popover changes the rows while it's open, and the size
    /// is still there after a relaunch.
    @MainActor
    func testListTextSizeAppliesLiveAndPersists() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)",
                                    expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let title = UITest.element("messages.title", in: app)
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let before = title.frame.height

        XCTAssertTrue(UITest.openTypography("messages.bar.typography", in: app, expecting: "type.list.larger"))
        let larger = UITest.element("type.list.larger", in: app)
        for _ in 0..<4 { larger.tapOrClick() }
        XCTAssertTrue(UITest.waitForText("21", of: UITest.element("type.list.size", in: app)))

        // Live: the list's title grew behind the popover.
        let grew = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in title.frame.height > before }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [grew], timeout: 5), .completed,
                       "the list title should grow while the popover is open (\(before) → \(title.frame.height))")
        XCTAssertTrue(UITest.dismissPopover("type.list.larger", in: app))

        app.terminate()
        let relaunched = UITest.launch(extra: [UITest.keepSettings])
        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)",
                                    expectingTitle: UITest.Fixture.renamedTitle, in: relaunched))
        XCTAssertTrue(UITest.openTypography("messages.bar.typography", in: relaunched, expecting: "type.list.size"))
        XCTAssertTrue(UITest.waitForText("21", of: UITest.element("type.list.size", in: relaunched)),
                      "the list's size should survive a relaunch")
        // The body's size is a separate setting and didn't move.
        UITest.dismissPopover("type.list.size", in: relaunched)
        XCTAssertTrue(UITest.openSettings(in: relaunched))
        XCTAssertTrue(UITest.scrollTo("type.body.size", in: relaunched))
        XCTAssertTrue(UITest.waitForText("17", of: UITest.element("type.body.size", in: relaunched)))
    }

    /// The theme and a Reading toggle survive a relaunch.
    @MainActor
    func testThemeAndReadingChoicesPersist() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app))
        let dark = UITest.filterSegment("Dark", in: app)
        XCTAssertTrue(dark.waitForExistence(timeout: 10))
        dark.tapOrClick()
        XCTAssertTrue(UITest.isChosen(dark))

        XCTAssertTrue(UITest.scrollTo("settings.reading.rendersMarkdown", in: app))
        XCTAssertTrue(UITest.isOn("settings.reading.rendersMarkdown", in: app))
        UITest.flip("settings.reading.rendersMarkdown", in: app)
        let off = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !UITest.isOn("settings.reading.rendersMarkdown", in: app) }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [off], timeout: 5), .completed, "Render Markdown should switch off")

        app.terminate()
        let relaunched = UITest.launch(extra: [UITest.keepSettings])
        XCTAssertTrue(UITest.openSettings(in: relaunched))
        let darkAgain = UITest.filterSegment("Dark", in: relaunched)
        XCTAssertTrue(darkAgain.waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.isChosen(darkAgain), "the theme should survive a relaunch")
        XCTAssertTrue(UITest.scrollTo("settings.reading.rendersMarkdown", in: relaunched))
        XCTAssertFalse(UITest.isOn("settings.reading.rendersMarkdown", in: relaunched),
                       "Render Markdown should stay off after a relaunch")
    }

    /// With Mark Read When Opened off, opening a message leaves the count.
    @MainActor
    func testOpeningWithoutMarkingRead() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.openSettings(in: app))
        XCTAssertTrue(UITest.scrollTo("settings.reading.marksReadOnOpen", in: app))
        UITest.flip("settings.reading.marksReadOnOpen", in: app)
        let off = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !UITest.isOn("settings.reading.marksReadOnOpen", in: app) }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [off], timeout: 5), .completed)
        XCTAssertTrue(UITest.closeSettings(in: app))

        XCTAssertTrue(UITest.select("sidebar.topic.\(UITest.Fixture.renamedTopic)",
                                    expectingTitle: UITest.Fixture.renamedTitle, in: app))
        let newest = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        newest.tapOrClick()
        XCTAssertTrue(UITest.element("detail.root", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.goBack(in: app))
        let subtitle = UITest.element("messages.subtitle", in: app)
        XCTAssertTrue(UITest.waitForText("\(UITest.Fixture.renamedUnread) unread", of: subtitle),
                      "opening shouldn't mark the message read")
        // The read would land a moment after the open, so give it the chance.
        XCTAssertFalse(UITest.waitForText("\(UITest.Fixture.renamedUnread - 1) unread", of: subtitle, timeout: 2),
                       "opening shouldn't mark the message read")
    }
}
