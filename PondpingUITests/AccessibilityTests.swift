//
//  AccessibilityTests.swift
//  PondpingUITests
//

import XCTest

/// The accessibility pass (#17): Xcode's accessibility audit on every screen,
/// at the default text size and at the largest accessibility size, plus the
/// VoiceOver labels the audit can't judge.
///
/// `performAccessibilityAudit()` is the audit Accessibility Inspector runs,
/// driven from a test, so "the Inspector audit is clean" is a test that stays
/// clean rather than a screenshot of one afternoon. Every issue on a screen is
/// collected before the test fails, so one run lists all of them.
///
/// Adapted from Pondscroll's `AccessibilityTests`, which asserts labels only.
nonisolated final class AccessibilityTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: - Audits

    @MainActor
    func testMainScreensPassTheAudit() throws {
        try auditMainScreens(extra: [])
    }

    /// The same screens at AX5, the largest Dynamic Type size. iOS only: the
    /// Mac has no Dynamic Type for the audit to check.
    @MainActor
    func testMainScreensPassTheAuditAtTheLargestTextSize() throws {
        #if os(macOS)
        throw XCTSkip("macOS has no Dynamic Type")
        #else
        try auditMainScreens(extra: UITest.largestTextSize)
        #endif
    }

    @MainActor
    func testAddServerAndSubscribePassTheAudit() throws {
        try auditSheets(extra: [])
    }

    @MainActor
    func testAddServerAndSubscribePassTheAuditAtTheLargestTextSize() throws {
        #if os(macOS)
        throw XCTSkip("macOS has no Dynamic Type")
        #else
        try auditSheets(extra: UITest.largestTextSize)
        #endif
    }

    @MainActor
    func testOnboardingPassesTheAudit() throws {
        let app = UITest.launch(UITest.base, extra: [OnboardingTests.showWelcome])
        var issues = Issues()
        XCTAssertTrue(UITest.element("welcome.root", in: app).waitForExistence(timeout: 10))
        // A sheet with no title: it has no bar for `sheetTop` to find.
        audit("welcome", in: app, sheet: "Welcome", into: &issues)
        issues.assertEmpty()
    }

    // MARK: - Labels the audit can't judge

    /// A row speaks as one line, with its read state and priority. On the
    /// Mac too since #22, where the row is a button: as a link's label,
    /// AppKit had reported its content with no role and an empty label.
    @MainActor
    func testMessageRowsSpeakAsOneLine() throws {
        let app = UITest.launch()
        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: app
        ))
        let row = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let label = row.label
        XCTAssertTrue(label.hasSuffix("unread"), "the row doesn't say it's unread: \(label)")
        XCTAssertGreaterThan(label.split(separator: ",").count, 2, "the row reads as a fragment: \(label)")
    }

    /// The controls that are only an SF Symbol: without a label VoiceOver
    /// reads the symbol's name.
    @MainActor
    func testIconButtonsAreLabelled() {
        let app = UITest.launch()
        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: app
        ))
        assertLabel("messages.bar.markAllRead", is: "Mark all as read", in: app)
        assertLabel("messages.bar.search", is: "Search", in: app)

        UITest.showSidebar(in: app)
        // `.firstMatch`: a toolbar button's identifier matches its image too.
        var buttons = ["sidebar.add"]
        #if os(macOS)
        // View Options is in the toolbar's overflow on the Mac, behind the
        // system's "more toolbar items", at the sidebar's default width.
        buttons.append("sidebar.refresh")
        #else
        buttons += ["sidebar.options", "sidebar.settings"]
        #endif
        for identifier in buttons {
            // Any type: on the Mac a toolbar `Menu` is a menu button.
            let button = UITest.element(identifier, in: app)
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(identifier) is missing")
            // AppKit names a menu button by its title, not its label.
            #if os(macOS)
            let name = button.label.isEmpty ? button.title : button.label
            #else
            let name = button.label
            #endif
            XCTAssertFalse(name.isEmpty, "\(identifier) has no label: \(button.debugDescription)")
        }
    }

    // MARK: - Screens

    @MainActor
    private func auditMainScreens(extra: [String]) throws {
        // The fixture dated back from last midnight, so the newest message is
        // at 23:59 yesterday whatever time this runs (#128). Dated from launch,
        // the day headings moved with the clock, and between midnight and
        // about 02:00 the message list failed with "Text clipped".
        let app = UITest.launch(UITest.seeded, extra: extra + [UITest.fixtureClock, "0"])
        var issues = Issues()

        XCTAssertTrue(UITest.element("sidebar.root", in: app).waitForExistence(timeout: 20))
        audit("sidebar", in: app, into: &issues)

        XCTAssertTrue(UITest.select(
            "sidebar.topic.\(UITest.Fixture.renamedTopic)",
            expectingTitle: UITest.Fixture.renamedTitle,
            in: app
        ))
        // The pinned dates, or the audit is back to depending on the clock
        // (#128).
        let heading = UITest.element("messages.group", in: app)
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertEqual(heading.text, "YESTERDAY", "the audit's fixture isn't pinned to last midnight")
        audit("message list", in: app, into: &issues)

        let newest = UITest.element("messages.row.\(UITest.Fixture.newestRenamedMessage)", in: app)
        XCTAssertTrue(newest.waitForExistence(timeout: 10))
        newest.tapOrClick()
        XCTAssertTrue(UITest.element("detail.body", in: app).waitForExistence(timeout: 10))
        audit("message detail", in: app, into: &issues)
        XCTAssertTrue(UITest.goBack(in: app))

        // The app's own confirmation for an `http` action (#122), which is
        // then cancelled. The one with an ordinary host: the audit calls the
        // fixture's long run of letters unreadable.
        XCTAssertTrue(UITest.scrollTo("messages.row.\(UITest.Fixture.httpActionMessage)", in: app))
        let row = UITest.element("messages.row.\(UITest.Fixture.httpActionMessage)", in: app)
        // At the largest size its middle can be under the iPad's bottom bar.
        if row.frame.midY > app.windows.firstMatch.frame.maxY * 0.85 { UITest.scroll(app, towardsEnd: true) }
        row.tapOrClick()
        XCTAssertTrue(UITest.scrollTo("detail.action.1", in: app))
        UITest.element("detail.action.1", in: app).tapOrClick()
        let cancel = UITest.element("detail.action.cancel", in: app)
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        audit("http confirmation", in: app, sheet: "Confirm Request", into: &issues)
        cancel.tapOrClick()
        XCTAssertTrue(UITest.goBack(in: app))

        XCTAssertTrue(UITest.openSettings(in: app))
        audit("settings", in: app, sheet: "Settings", into: &issues)
        // Its own page since #63, so the Settings audit no longer reaches it.
        XCTAssertTrue(UITest.openUsageByTopic(in: app))
        audit("usage by topic", in: app, sheet: "Usage by Topic", into: &issues)
        XCTAssertTrue(UITest.leaveUsageByTopic(in: app))
        UITest.closeSettings(in: app)

        issues.assertEmpty()
    }

    @MainActor
    private func auditSheets(extra: [String]) throws {
        let app = UITest.launch(UITest.base, extra: extra)
        var issues = Issues()

        let addServer = UITest.element("sidebar.empty.addServer", in: app)
        XCTAssertTrue(addServer.waitForExistence(timeout: 10))
        audit("empty sidebar", in: app, into: &issues)
        addServer.tapOrClick()
        let address = UITest.element("addServer.address", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        audit("add server", in: app, sheet: "Add Server", into: &issues)

        UITest.type("ntfy.example.com", into: address)
        UITest.element("addServer.add", in: app).tapOrClick()
        let pushDone = UITest.element("pushSetup.done", in: app)
        XCTAssertTrue(pushDone.waitForExistence(timeout: 10))
        audit("instant push setup", in: app, sheet: "Instant Push", into: &issues)
        pushDone.tapOrClick()

        let subscribe = UITest.element("sidebar.empty.subscribe", in: app)
        XCTAssertTrue(subscribe.waitForExistence(timeout: 10))
        subscribe.tapOrClick()
        XCTAssertTrue(UITest.element("subscribe.topic", in: app).waitForExistence(timeout: 5))
        audit("subscribe", in: app, sheet: "Subscribe", into: &issues)
        UITest.element("subscribe.cancel", in: app).tapOrClick()

        issues.assertEmpty()
    }

    // MARK: - Helpers

    /// Every issue the audits found, with the screen it was on.
    private struct Issues {
        var found: [String] = []

        func assertEmpty(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(
                found.isEmpty,
                "\(found.count) accessibility issue(s):\n" + found.joined(separator: "\n"),
                file: file,
                line: line
            )
        }
    }

    /// Runs the audit and records every issue instead of failing on the first,
    /// so one run lists them all. An issue `exemption(for:in:sheet:largestText:)` explains
    /// away is printed with its reason and doesn't fail the test. `sheet` is
    /// the title of the sheet on top, if one is.
    ///
    /// **Dynamic Type is audited only at the largest size.** At the default
    /// size the audit reported system `Form` headers and footers, whose fonts
    /// are plain text styles, as "partially unsupported", and stopped at AX5.
    /// AX5 is where text that doesn't grow would show, so that run checks it.
    ///
    /// **Contrast is audited on its own.** In a run of every type, contrast
    /// issues came back as a bare `SwiftUI.AccessibilityNode` with no element
    /// to say where they were; alone, they carry their element and frame.
    @MainActor
    private func audit(_ screen: String, in app: XCUIApplication, sheet: String? = nil, into issues: inout Issues) {
        let largestText = app.launchArguments.contains(UITest.largestTextSize[1])
        var types = XCUIAccessibilityAuditType.all
        #if os(iOS)
        if !largestText { types.remove(.dynamicType) }
        #endif
        types.remove(.contrast)

        var found: [String] = []
        // How often each kind of report that has to go away on a second look
        // was seen in the first one.
        var passing: [String: Int] = [:]
        var passes = [types, .contrast]
        var isSecondLook = false
        while !passes.isEmpty {
            let pass = passes.removeFirst()
            do {
                try app.performAccessibilityAudit(for: pass) { issue in
                    let element = issue.element.map {
                        "\($0.elementType.rawValue) '\($0.identifier)' '\($0.label)' \($0.frame)"
                    } ?? "no element: \(issue.detailedDescription)"
                    let line = "[\(screen)] \(issue.compactDescription) — \(element)"
                    var reason = Self.exemption(for: issue, in: app, sheet: sheet, largestText: largestText)
                    if reason == Self.firstLookReason {
                        // Still there the second time, so it's real (#141).
                        // Two rows' hosts are on screen, so a third of a kind
                        // is something else (#128).
                        passing[issue.compactDescription, default: 0] += 1
                        if isSecondLook || passing[issue.compactDescription, default: 0] > 2 { reason = nil }
                    }
                    if let reason {
                        print("[Pondping a11y] exempt (\(reason)): \(line)")
                    } else {
                        found.append(line)
                    }
                    return true
                }
            } catch {
                found.append("[\(screen)] the audit failed to run: \(error)")
            }
            if !passing.isEmpty, !isSecondLook {
                isSecondLook = true
                passes = [types] + passes
            } else {
                isSecondLook = false
                passing = [:]
            }
        }
        for line in found { print("[Pondping a11y] \(line)") }
        if !found.isEmpty {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "a11y-\(screen)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        issues.found += found
    }

    /// Why an issue isn't Pondping's to fix, or nil when it is. Each reason was
    /// checked against a screenshot of the screen it came from (#17), and
    /// every exempt issue is still printed, so a run shows what was waved
    /// through.
    @MainActor
    private static func exemption(
        for issue: XCUIAccessibilityAuditIssue,
        in app: XCUIApplication,
        sheet: String?,
        largestText: Bool
    ) -> String? {
        // A warning, not a failure: the audit's own band just under the
        // threshold. It lands on the system's grouped-form header and footer
        // greys, which Increase Contrast darkens.
        if issue.auditType == .contrast, issue.compactDescription.localizedCaseInsensitiveContains("nearly") {
            return "contrast nearly passed"
        }
        // A prediction, at the default size, that text "may be clipped at
        // larger Dynamic Type sizes". The AX5 run of the same screen is the
        // test of it, and clipping there fails.
        #if os(iOS)
        if !largestText, issue.auditType == .textClipped,
           issue.compactDescription.localizedCaseInsensitiveContains("larger Dynamic Type")
            || issue.detailedDescription.localizedCaseInsensitiveContains("larger Dynamic Type") {
            return "checked at AX5"
        }
        #endif
        // An iPad's form sheet leaves the panes visible, dimmed, behind it,
        // and a modal sheet takes them out of the accessibility tree on
        // purpose. The audit reads their text off the screenshot and finds no
        // element for it. Never seen on the iPhone, whose sheets cover the
        // screen, so it stays strict there.
        if issue.element == nil, sheet != nil, isRegularWidthIOS,
           issue.compactDescription.localizedCaseInsensitiveContains("inaccessible text") {
            return "behind an iPad sheet"
        }
        // The first audit after Usage by Topic opens on the iPad at AX5 reports
        // its two visible hosts, `ntfy.pond.example:8443`, as clipped (#128),
        // and about one time in six as text that can't grow (#141), with no
        // element. They're drawn whole, and the failed run's recording shows
        // them growing with every size the audit tries. A second audit of the
        // same page is clean, so `audit` takes one and fails what repeats.
        //
        // Only without an element: a host planted with a fixed font was
        // reported with its element, and in one audit of six, so asking
        // for that one twice would hide it. Nothing else backs this page up,
        // so look at it by eye when its rows change (note 16).
        #if os(iOS)
        if issue.element == nil, [.textClipped, .dynamicType].contains(issue.auditType), largestText,
           sheet == "Usage by Topic", isRegularWidthIOS {
            return firstLookReason
        }
        #endif
        #if os(macOS)
        // Children with no attributes at all, not even a role, left in the
        // hosting views of a `List`'s recycled rows. Their parent doesn't list
        // them, and the audit can't resolve them to an element. VoiceOver
        // can't land on something with no role (#22).
        if issue.element == nil, issue.auditType == .parentChild {
            return "dead List cell node"
        }
        #endif
        guard let element = issue.element else { return nil }
        let frame = element.frame
        #if os(macOS)
        // SwiftUI's menus and pop-ups on AppKit answer `AXPress` but not
        // `AXShowMenu`, which the audit wants. `AXPress`, VoiceOver's
        // VO-Space, opens the menu: checked on the Add menu and the Sign-in
        // picker (#22). Adding `.accessibilityAction(.showMenu)` makes the
        // action appear, but SwiftUI has no way to open a `Menu` from code, so
        // it would be an action that does nothing.
        if issue.auditType == .action, [.menuButton, .popUpButton].contains(element.elementType) {
            return "menu opens on AXPress"
        }
        // SwiftUI gives a link inside a `Text` no `AXPress` on the Mac. The
        // text around it carries one "Open …" action per link instead
        // (`LinkAccessibilityActions`), which VoiceOver offers and VO-Space
        // opens (#22). Checked with VoiceOver; XCUITest can't see custom
        // actions. `PlainText.links(in:)` has its unit test.
        if issue.auditType == .action, element.elementType == .link {
            return "opened through the text's actions"
        }
        // SwiftUI's own containers on AppKit: the split view's groups and the
        // list's scroll view, which have nothing to describe, and the toolbar's
        // system overflow button.
        if issue.auditType == .sufficientElementDescription,
           [.group, .scrollView, .outline, .table].contains(element.elementType)
            || element.label == "more toolbar items" {
            return "AppKit container"
        }
        #endif
        if issue.auditType == .contrast {
            // WCAG 1.4.3 exempts inactive controls, and a disabled button is
            // meant to look dim: Add before an address is typed, Reset at the
            // defaults.
            if !element.isEnabled { return "disabled control" }
            // Rows scroll under the floating bottom bar's glass by design. The
            // audit failed the two rows under it and passed the same list
            // scrolled, and a six-message list that never reaches the bar.
            if let bar = bottomBarFrame(in: app), bar.intersects(frame) {
                return "under the bottom bar"
            }
            // The list behind a sheet is dimmed on purpose.
            if let sheet, let top = sheetTop(sheet, in: app), frame.minY < top {
                return "behind the sheet"
            }
            #if os(macOS)
            // The same on the Mac, where a sheet has no navigation bar to
            // find its top by: the sidebar row beside the `http`
            // confirmation (#122).
            if sheet != nil, app.sheets.firstMatch.exists, !app.sheets.firstMatch.frame.intersects(frame) {
                return "behind the sheet"
            }
            #endif
            // The Mac's Settings is its own window, which can open over the
            // main one. The audit reads the screenshot's pixels, so text the
            // window covers is measured against the window on top of it: the
            // Backups sidebar row failed under Settings' title bar, with its
            // own text nowhere in sight (#75). Only elements outside that
            // window and under its frame; Settings' own text is still checked.
            if sheet != nil, isCoveredBySettingsWindow(element, frame: frame, in: app) {
                return "behind the Settings window"
            }
            #if os(macOS)
            // Sampled from the audit's own screenshots on macOS 27, each of
            // these is 5.2:1 to 12.9:1: secondary text on the dark sidebar,
            // the list's subtitle and empty state, a Settings row, the welcome.
            if Self.macContrastChecked.contains(element.identifier) {
                return "pixel-checked on the Mac"
            }
            #endif
            // The iPad's sidebar floats over the list as Liquid Glass. The
            // audit failed text there that samples at 4.7:1 to 16:1 in its own
            // screenshot, and a list header whose frame runs on under the
            // glass. The iPhone audits the same sidebar views at full width,
            // so their colors are still checked.
            if isRegularWidthIOS, UITest.element("sidebar.root", in: app).frame.intersects(frame) {
                return "under the iPad's glass sidebar"
            }
        }
        // Both draw in full at the default size and at AX5 (screenshots in
        // docs/notes/16-accessibility-and-performance.md), and the flag stayed through every
        // layout change tried: a taller field, padding, a fixed-size text, the
        // text as its own element. The field's placeholder uses under half
        // its width at the default size.
        #if os(iOS)
        if issue.auditType == .textClipped, Self.drawnInFull.contains(element.identifier) {
            return "drawn in full"
        }
        // A server's host wrapping over several lines at AX5, all of it
        // drawn. The audit reaches the bare `Text` inside the header's one
        // combined element, so it has no identifier and is matched by its
        // header instead. It surfaced when #39 removed the title block and
        // the first header moved up into the screen; `fixedSize` didn't
        // clear it.
        if issue.auditType == .textClipped, element.identifier.isEmpty, !element.label.isEmpty,
           app.descendants(matching: .any)["sidebar.server.\(element.label)"].exists {
            return "drawn in full"
        }
        #endif
        // Navigation-bar buttons are system Liquid Glass capsules. The audit
        // failed Cancel's black text on a white capsule for contrast, and the
        // bar caps its text size by design and offers the Large Content Viewer
        // instead.
        #if os(iOS)
        let systemBarTypes: XCUIAccessibilityAuditType = [.contrast, .dynamicType]
        #else
        let systemBarTypes: XCUIAccessibilityAuditType = [.contrast]
        #endif
        if systemBarTypes.contains(issue.auditType), isInNavigationBar(element, in: app) {
            return "system navigation bar"
        }
        return nil
    }

    private static let firstLookReason = "no element, and gone on a second audit"

    /// Whether `element` is in another window and under the Mac's Settings
    /// window (#75), on its root or on Usage by Topic (#63). An element with
    /// no identifier can't be told apart from one inside Settings, so it
    /// stays checked.
    @MainActor
    private static func isCoveredBySettingsWindow(_ element: XCUIElement, frame: CGRect, in app: XCUIApplication) -> Bool {
        #if os(macOS)
        guard !element.identifier.isEmpty else { return false }
        var settings = app.windows.containing(.any, identifier: "settings.root").firstMatch
        if !settings.exists {
            settings = app.windows.containing(.any, identifier: "settings.usage.page").firstMatch
        }
        guard settings.exists, settings.frame.contains(frame) else { return false }
        return !settings.descendants(matching: .any)[element.identifier].exists
        #else
        false
        #endif
    }

    /// An iPad, or any iOS device showing both columns.
    @MainActor
    private static var isRegularWidthIOS: Bool {
        #if os(iOS)
        !UITest.isCompact
        #else
        false
        #endif
    }

    /// Mac text whose contrast was measured from the audit's screenshots.
    private static let macContrastChecked: Set<String> = [
        "sidebar.noInstantPush", "messages.subtitle",
        "messages.empty", "settings.server.ntfy.sh", "welcome.root",
        // #22: the muted row's title, bell and count are 11.9:1, 5.5:1 and
        // 5.3:1, and the check's footer is 6.4:1.
        "sidebar.topic.ci-builds", "pushSetup.checkFooter",
        // #63's "‹ Settings" button moved Usage by Topic down 44 points,
        // and from then the audit failed this last row, alone. In the
        // audit's screenshot it's the same as the rows above it, which
        // pass: 11.2:1 for the name and 5.0:1 for the host and count, on
        // (38, 38, 38). Without the button it passed; a safe-area inset in
        // place of the VStack left the row where it was and still failed.
        "settings.usage.topic.quiet-topic",
        // #122's two boxes of the publisher's words: in the audit's
        // screenshot the name above each is 5.9:1 and the words 12:1.
        "httpAction.path", "httpAction.label",
    ]

    /// Text the audit calls clipped that the screen shows whole (#17).
    private static let drawnInFull: Set<String> = ["addServer.address", "sidebar.noInstantPush"]

    /// The message list's floating bar, from its end buttons: the bar itself
    /// carries no identifier, because one on the container would replace its
    /// children's.
    @MainActor
    private static func bottomBarFrame(in app: XCUIApplication) -> CGRect? {
        let first = app.buttons["messages.bar.markAllRead"].firstMatch
        let last = app.buttons["messages.bar.typography"].firstMatch
        guard first.exists, last.exists else { return nil }
        return first.frame.union(last.frame).insetBy(dx: -Self.barMargin, dy: -Self.barMargin)
    }

    /// The glass capsule's padding around its buttons, and then some.
    private static let barMargin: CGFloat = 24

    /// The top of the sheet titled `title`: its navigation bar's top edge.
    @MainActor
    private static func sheetTop(_ title: String, in app: XCUIApplication) -> CGFloat? {
        #if os(macOS)
        return nil
        #else
        let bar = app.navigationBars[title].firstMatch
        return bar.exists ? bar.frame.minY : nil
        #endif
    }

    @MainActor
    private static func isInNavigationBar(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        #if os(macOS)
        let bars = app.toolbars.allElementsBoundByIndex
        #else
        let bars = app.navigationBars.allElementsBoundByIndex
        #endif
        let frame = element.frame
        return bars.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(frame) }
    }

    @MainActor
    private func assertLabel(_ identifier: String, is expected: String, in app: XCUIApplication) {
        let element = app.buttons[identifier].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(identifier) is missing")
        XCTAssertEqual(element.label, expected, "\(identifier) reads the wrong label")
    }
}
