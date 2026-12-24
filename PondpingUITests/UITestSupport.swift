//
//  UITestSupport.swift
//  PondpingUITests
//

import XCTest
#if os(macOS)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Shared launch and query helpers for the UI-test target (#5). Adapted from
/// Pondscroll's `UITestSupport`.
///
/// Every test launches with `-PondpingUITesting` (an in-memory store and a
/// wiped scratch defaults suite), and the ones that need content add
/// `-PondpingUITestFixture`. No test here touches the network.
enum UITest {

    static let base = ["-PondpingUITesting"]
    static let seeded = base + ["-PondpingUITestFixture"]
    /// Followed by seconds after the last midnight: the fixture is dated back
    /// from then instead of from launch (#128, `UITestFixture.clockArgument`).
    static let fixtureClock = "-PondpingUITestFixtureSinceMidnight"
    /// The second launch of a restore test: keeps what the first one wrote.
    static let keepSettings = "-PondpingUITestKeepSettings"
    /// Followed by blank lines to put above the `http` action's buttons (#129,
    /// `UITestFixture.actionLinesArgument`).
    static let actionLines = "-PondpingUITestFixtureActionLines"
    /// Followed by a link, which the `http` actions' message then opens with
    /// its only action (#135, `UITestFixture.viewActionArgument`).
    static let viewAction = "-PondpingUITestFixtureViewAction"
    /// Gives every offline server's account saved topics (#79,
    /// `OfflineNtfyAPI.accountArgument`).
    static let account = "-PondpingUITestAccount"
    /// Gives the fake tip store something to sell (#65).
    static let tipOffers = "-PondpingUITestTipOffers"
    /// AX5, the largest Dynamic Type size, for this launch only (#17). A
    /// launch argument rather than the simulator's setting, so a failed run
    /// can't leave the simulator at that size for the next suite.
    static let largestTextSize = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    /// The corpus's shape, mirrored from `UITestFixture` in the app, which
    /// `UITestFixtureTests` pins.
    enum Fixture {
        static let unreadCount = 38
        /// Renamed from `backups-7Qx2`, with 18 unread.
        static let renamedTopic = "backups-7Qx2"
        static let renamedTitle = "Backups"
        static let renamedUnread = 18
        /// The renamed topic's newest message, unread and markdown
        /// (`UITestFixture.messageID(topicIndex: 0, index: 0)`).
        static let newestRenamedMessage = "fx0m0"
        /// Its message with an `http` action, the second of its two
        /// (`UITestFixture.httpActionID`).
        static let httpActionMessage = "fx0m2"

        /// #8's topic, behind `lastReadArgument`: 50 messages, 10 new since
        /// the marker. `fx5m9` is the oldest new one, `fx5m10` the marker.
        static let lastReadArgument = "-PondpingUITestFixtureLastRead"
        static let deepLinkArgument = "-PondpingUITestDeepLink"
        static let lastReadTopic = "reading-x4Lp"
        static let lastReadTitle = "Reading"
        static let lastReadUnread = 10
        static let firstNewMessage = "fx5m9"
    }

    // MARK: - Launch

    @MainActor
    static func launch(_ arguments: [String] = seeded, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        #if os(macOS)
        // Window restoration is per app, not per launch: once Pondping quits
        // with its window closed, every later launch comes back with no window,
        // and the whole suite fails at "sidebar.root" (#9's Mac run). Each test
        // starts from the scene's default window instead.
        //
        // **First, before the app's own flags** (#16). Arguments become user
        // defaults in `-key value` pairs, and Pondping's flags have no value,
        // so after an odd number of them `-ApplePersistenceIgnoreState` was
        // read as the last flag's value, and the `YES` left on its own looks
        // like a document to open, which a Mac app opens instead of its
        // window. That was #9's "half the launches have no window": every
        // launch with an odd number of extra arguments, every time.
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        #endif
        app.launchArguments += arguments + extra
        app.launch()
        #if os(macOS)
        // And when a window still doesn't come up (a third of #9's second Mac
        // run did, with the flag), ask for one. Since #16 the Mac has one
        // `Window` scene, presented at every launch, and ⌘N is Subscribe, so
        // the fallback is the window's own item in the Window menu. Logged,
        // so a run shows whether `.defaultLaunchBehavior(.presented)` ended
        // the problem.
        if !app.windows.firstMatch.waitForExistence(timeout: 10) {
            print("[Pondping UI test] launched with no window; activating")
            app.activate()
            if !app.windows.firstMatch.waitForExistence(timeout: 5) {
                print("[Pondping UI test] still no window; opening it from the Window menu")
                openWindowFromWindowMenu(in: app)
            }
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Pondping opened no window")
            // A window that came up late may not be the key window, and a
            // Mac swallows the first click in one to make it key.
            app.windows.firstMatch.click()
        }
        bringToFront(app)
        #endif
        return app
    }

    /// Opens a link in the running app.
    ///
    /// **Not `app.open(url)` on the Mac** (#36). There it starts a second
    /// instance of the app, with the same launch arguments, instead of
    /// handing the link to the running one. XCUITest only terminates the
    /// instance it launched, so the second outlived its test and, for the
    /// rest of the suite, took the front whenever a test's app quit. The
    /// next test's app then launched in the background, and its clicks
    /// failed with "not foreground" or the app's own window reported as an
    /// "interrupting element". Every failure in #36 came at or after
    /// `LinkTests`. Instead, Launch Services gets the link aimed at the
    /// running instance's own bundle, which reuses that instance.
    @MainActor
    static func open(_ url: URL, in app: XCUIApplication,
                     file: StaticString = #filePath, line: UInt = #line) {
        #if os(macOS)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        guard running.count == 1, let bundle = running[0].bundleURL else {
            XCTFail("expected one running Pondping, found \(running.count)", file: file, line: line)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let opened = XCTestExpectation(description: "Launch Services opened \(url)")
        NSWorkspace.shared.open([url], withApplicationAt: bundle, configuration: configuration) { _, error in
            if let error { XCTFail("couldn't open \(url): \(error)", file: file, line: line) }
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed, file: file, line: line)
        XCTAssertEqual(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).count, 1,
                       "opening a link shouldn't start a second Pondping", file: file, line: line)
        bringToFront(app, file: file, line: line)
        #else
        app.open(url)
        #endif
    }

    static let bundleIdentifier = "ca.pickysysadmin.Pondping"

    #if os(macOS)
    /// One real click, in screen points from the top left. `state` is 2 for
    /// the second click of a double click.
    @MainActor
    static func click(at point: CGPoint, state: Int64) {
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: state)
            event?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

    /// Makes sure Pondping is the active app before a test clicks anything
    /// (#36). macOS 27 activates apps cooperatively, so `launch()` and
    /// `open(_:)` can leave the window up but the app in the background.
    /// XCUITest then hit-tests a control, finds only the app's own window
    /// there, spends about 6 s treating that window as an "interrupting
    /// element", and activates the app at last. That activation eats the
    /// click, and the next step finds nothing. That was the suite's
    /// order-dependent failures: whichever test launched while focus hadn't
    /// come back yet.
    @MainActor
    static func bringToFront(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        guard app.state != .runningForeground else { return }
        print("[Pondping UI test] app in the background (state \(app.state.rawValue)); activating")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10),
                      "Pondping didn't come to the front", file: file, line: line)
    }
    #endif

    /// The Window menu's own item for the one window (#16). **Scoped to the
    /// Window menu** (#36): a bare `menuBars.menuItems["Pondping"]` also
    /// matches  ▸ Recent Items ▸ Pondping, which appears once the app has
    /// been launched enough times, so the test walked into Recent Items and
    /// opened nothing.
    @MainActor
    static func openWindowFromWindowMenu(in app: XCUIApplication) {
        let windowMenu = app.menuBars.menuBarItems["Window"]
        windowMenu.click()
        windowMenu.menuItems["Pondping"].firstMatch.click()
    }

    /// iPhone collapses the split into a stack, so only one column is on
    /// screen at a time. iPad and Mac show both.
    @MainActor
    static var isCompact: Bool {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    // MARK: - Queries

    /// `descendants(matching: .any)`, always. A plain `app.buttons[…]` misses a
    /// control whose element type differs between UIKit and AppKit.
    @MainActor
    static func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    // MARK: - Navigation

    /// Brings Pane 1 back on a phone, where Pane 2 covers it. A no-op on iPad
    /// and Mac, which show both.
    ///
    /// **It goes back only when Pane 2 is on screen**, not whenever the
    /// sidebar looks unhittable. Right after launch the sidebar isn't hittable
    /// yet, and the first navigation-bar button on Pane 1 is the Settings gear,
    /// so "go back if the sidebar isn't hittable" opened Settings and sent the
    /// next tap into the sheet.
    @MainActor
    static func showSidebar(in app: XCUIApplication) {
        guard isCompact else { return }
        let anyPane = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN {'sidebar.root', 'messages.root'}")
        )
        _ = anyPane.firstMatch.waitForExistence(timeout: 20)
        // Pane 2 is on screen when its list is in the tree, and the way back
        // is the bar's `BackButton`, which Pane 1 doesn't have. Not "the
        // title is hittable" (#38): a list scrolled a little past its top
        // tucks the large title under the bar, so the helper stayed on
        // Pane 2 and waited 20 s for a sidebar row that wasn't there.
        guard element("messages.root", in: app).exists else { return }
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        guard back.exists else { return }
        back.tapOrClick()
        _ = element("sidebar.root", in: app).waitForExistence(timeout: 10)
    }

    /// Selects a sidebar row and waits for Pane 2 to show it.
    @discardableResult
    @MainActor
    static func select(_ rowIdentifier: String, expectingTitle title: String, in app: XCUIApplication) -> Bool {
        showSidebar(in: app)
        let row = element(rowIdentifier, in: app)
        guard row.waitForExistence(timeout: 20) else { return false }
        row.tapOrClick()
        return waitForPane2(title: title, in: app)
    }

    @MainActor
    static func waitForPane2(title: String, in app: XCUIApplication, timeout: TimeInterval = 10) -> Bool {
        let heading = element("messages.title", in: app)
        // `value` as well as `label`: AppKit reports a `StaticText`'s words as
        // its value and leaves the label empty, even with `.accessibilityLabel`.
        let predicate = NSPredicate(format: "label == %@ OR value == %@", title, title)
        let found = XCTNSPredicateExpectation(predicate: predicate, object: heading)
        guard XCTWaiter.wait(for: [found], timeout: timeout) == .completed else {
            // The tree, so a failure says what *was* on screen.
            print("[Pondping UI test] Pane 2 never showed '\(title)':\n\(app.debugDescription)")
            return false
        }
        return true
    }

    /// A segment of Pane 2's Unread/All picker. UIKit exposes segments as
    /// buttons; AppKit's segmented control is a `RadioGroup` of radio buttons.
    @MainActor
    static func filterSegment(_ name: String, in app: XCUIApplication) -> XCUIElement {
        #if os(macOS)
        app.radioButtons[name].firstMatch
        #else
        app.buttons[name].firstMatch
        #endif
    }

    /// Whether a segment is the chosen one. A radio button reports it as a
    /// value of 1 rather than through `isSelected`.
    @MainActor
    static func isChosen(_ segment: XCUIElement) -> Bool {
        segment.isSelected || (segment.value as? Int) == 1
    }

    /// Closes the message detail (#7) with the navigation's Back button, and
    /// says whether the detail actually went away.
    ///
    /// On the Mac it's the toolbar's `Back` button. ⌘[ works since #16 (the Go
    /// menu), and `MacKeyboardTests` checks it, but the other tests stay on
    /// the button so they don't depend on the menu. On iOS
    /// UIKit identifies the button as `BackButton`, on the phone's stack and
    /// the iPad's detail column alike.
    @discardableResult
    @MainActor
    static func goBack(in app: XCUIApplication) -> Bool {
        #if os(macOS)
        let back = app.buttons["Back"].firstMatch
        #else
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        #endif
        guard back.waitForExistence(timeout: 5) else { return false }
        back.tapOrClick()
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element("detail.root", in: app)
        )
        return XCTWaiter.wait(for: [gone], timeout: 10) == .completed
    }

    /// Waits for an element to be on screen. A landing scroll (#8) runs a
    /// moment after the rows appear, so `exists` alone passes too early and
    /// `isHittable` once may fail too early.
    @MainActor
    static func waitForHittable(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
        return XCTWaiter.wait(for: [hittable], timeout: timeout) == .completed
    }

    /// Taps a text field and types into it once it has keyboard focus.
    ///
    /// The first field focused on a freshly booted simulator under GENTLE
    /// never got keyboard focus from its tap, so `typeText` failed with
    /// "Neither element nor any descendant has keyboard focus" (#38).
    /// AccessibilityTests runs first in the full suite, so it failed there
    /// and passed alone. A second tap, once the app has settled, gives the
    /// field focus within seconds.
    @MainActor
    static func type(_ text: String, into field: XCUIElement, timeout: TimeInterval = 30) {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<2 {
            field.tapOrClick()
            let wait = XCTNSPredicateExpectation(predicate: focused, object: field)
            if XCTWaiter.wait(for: [wait], timeout: timeout / 2) == .completed { break }
            print("[Pondping UI test] \(field.identifier) has no keyboard focus yet; tapping again")
        }
        field.typeText(text)
    }

    /// Waits for an element to go away, or with `hittable`, to leave the
    /// screen while it stays in the tree (a row scrolled off, #16).
    @MainActor
    static func waitForGone(_ element: XCUIElement, hittable: Bool = false, timeout: TimeInterval = 10) -> Bool {
        let format = hittable ? "exists == false OR hittable == false" : "exists == false"
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter.wait(for: [gone], timeout: timeout) == .completed
    }

    /// Waits for an element's text (`XCUIElement.text`) to become `expected`.
    @MainActor
    static func waitForText(_ expected: String, of element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label == %@ OR value == %@", expected, expected)
        let found = XCTNSPredicateExpectation(predicate: predicate, object: element)
        guard XCTWaiter.wait(for: [found], timeout: timeout) == .completed else {
            print("[Pondping UI test] wanted '\(expected)', saw '\(element.text)'")
            return false
        }
        return true
    }

    /// Waits for an element's text to contain `part`: for a combined
    /// accessibility element, whose label joins several lines (#13).
    @MainActor
    static func waitForText(containing part: String, of element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", part, part)
        let found = XCTNSPredicateExpectation(predicate: predicate, object: element)
        guard XCTWaiter.wait(for: [found], timeout: timeout) == .completed else {
            print("[Pondping UI test] wanted text containing '\(part)', saw '\(element.text)'")
            return false
        }
        return true
    }

    /// Opens Settings: the gear on iOS and iPadOS, ⌘, on the Mac.
    @discardableResult
    @MainActor
    static func openSettings(in app: XCUIApplication) -> Bool {
        #if os(macOS)
        app.typeKey(",", modifierFlags: .command)
        #else
        showSidebar(in: app)
        // `.firstMatch`: a toolbar button's identifier matches both the button
        // and its image.
        let gear = app.buttons["sidebar.settings"].firstMatch
        guard gear.waitForExistence(timeout: 10) else { return false }
        gear.tapOrClick()
        #endif
        return element("settings.root", in: app).waitForExistence(timeout: 10)
    }

    /// Pushes Usage by Topic from Settings' Usage section (#63). More swipes
    /// than `scrollTo`'s default: at the largest text size the row is further
    /// down than eight swipes reach.
    @discardableResult
    @MainActor
    static func openUsageByTopic(in app: XCUIApplication) -> Bool {
        guard scrollTo("settings.usage.byTopic", in: app, attempts: 24) else { return false }
        element("settings.usage.byTopic", in: app).tapOrClick()
        return element("settings.usage.page", in: app).waitForExistence(timeout: 10)
    }

    /// Back from Usage by Topic to Settings (#63). `goBack` is the main
    /// window's and waits for the detail pane to go. On the Mac the page draws
    /// its own "Settings" button in place of the toolbar's centred arrow.
    @discardableResult
    @MainActor
    static func leaveUsageByTopic(in app: XCUIApplication) -> Bool {
        #if os(macOS)
        let back = app.buttons["settings.usage.back"].firstMatch
        #else
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        #endif
        guard back.waitForExistence(timeout: 5) else { return false }
        back.tapOrClick()
        return element("settings.usage.page", in: app).waitForNonExistence(timeout: 10)
            && element("settings.root", in: app).waitForExistence(timeout: 10)
    }

    // MARK: - Scrolling and popovers (#9, from Pondscroll)

    /// One scroll gesture. `swipeUp()` on an AppKit application fails ("Unable
    /// to find hit point"), so the Mac scrolls a scroll view by wheel delta.
    @MainActor
    static func scroll(_ element: XCUIElement, towardsEnd: Bool) {
        #if os(macOS)
        element.scroll(byDeltaX: 0, deltaY: towardsEnd ? -180 : 180)
        #else
        if towardsEnd { element.swipeUp() } else { element.swipeDown() }
        #endif
    }

    /// Scrolls until an identifier resolves, or gives up. A `Form` is lazy in
    /// both directions, so a row out of view doesn't exist at all. Searches
    /// down, then back up past the start. On the Mac every scroll view is
    /// scrolled, because the main window and the Settings window can both be
    /// up and which comes back first isn't fixed.
    @MainActor
    static func scrollTo(_ identifier: String, in app: XCUIApplication, attempts: Int = 8) -> Bool {
        let target = element(identifier, in: app)
        if target.exists { return true }
        for towardsEnd in [true, false] {
            for _ in 0..<(towardsEnd ? attempts : attempts * 2) {
                #if os(macOS)
                let scrollables = app.scrollViews.allElementsBoundByIndex
                #else
                let scrollables = [app as XCUIElement]
                #endif
                for scrollable in scrollables { scroll(scrollable, towardsEnd: towardsEnd) }
                if target.exists { return true }
            }
        }
        return target.exists
    }

    /// Opens a typography popover by its button, and waits for `control`.
    /// `.firstMatch`: a toolbar button's identifier matches its image too.
    @discardableResult
    @MainActor
    static func openTypography(_ identifier: String, in app: XCUIApplication, expecting control: String) -> Bool {
        let button = app.buttons[identifier].firstMatch
        guard button.waitForExistence(timeout: 10) else { return false }
        button.tapOrClick()
        return element(control, in: app).waitForExistence(timeout: 10)
    }

    /// Closes an open popover and waits until it's gone, because a popover
    /// still up swallows the next tap. iOS taps UIKit's dismiss region by name
    /// (Pondscroll found a fixed point could land on content instead).
    @discardableResult
    @MainActor
    static func dismissPopover(_ control: String, in app: XCUIApplication) -> Bool {
        let target = element(control, in: app)
        for _ in 0..<3 {
            guard target.exists else { return true }
            #if os(macOS)
            app.typeKey(.escape, modifierFlags: [])
            #else
            let dismissRegion = app.otherElements["PopoverDismissRegion"]
            if dismissRegion.exists {
                dismissRegion.tapOrClick()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
            }
            #endif
            if target.waitForNonExistence(timeout: 2) { return true }
        }
        return !target.exists
    }

    /// Flips a `Toggle` in a `Form`. iOS reports it as a switch, and the
    /// switch itself (not the row's label) takes the tap. The Mac draws a
    /// checkbox or a switch.
    @MainActor
    static func flip(_ identifier: String, in app: XCUIApplication) {
        #if os(macOS)
        element(identifier, in: app).click()
        #else
        let toggle = app.switches[identifier].firstMatch
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        #endif
    }

    /// A toggle's state: "1" or "0" on both platforms (`value` as a number on
    /// the Mac, a string on iOS).
    @MainActor
    static func isOn(_ identifier: String, in app: XCUIApplication) -> Bool {
        let value = element(identifier, in: app).value
        if let number = value as? Int { return number == 1 }
        return (value as? String) == "1"
    }

    /// Picks an option from a menu-style `Picker`: a pop-up button on the
    /// Mac, a menu of buttons on iOS. Moved here from `LiveServerTests` for
    /// #11's retention pickers.
    @MainActor
    static func choose(_ option: String, in identifier: String, app: XCUIApplication) {
        let picker = element(identifier, in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "\(identifier) should exist")
        #if !os(macOS)
        // `scrollTo` stops as soon as a row exists, which can leave it under
        // the navigation bar. A tap there goes to the bar and no menu opens.
        // #28's longer Reading footer moved Retention's picker there in the
        // full suite.
        let bar = app.navigationBars.firstMatch
        if bar.exists, picker.frame.minY < bar.frame.maxY + 8 {
            app.swipeDown()
        }
        #endif
        picker.tapOrClick()
        #if os(macOS)
        let item = app.menuItems[option]
        #else
        let item = app.buttons[option]
        #endif
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the \(option) option should be offered")
        item.tapOrClick()
    }

    /// Closes Settings. macOS uses the window's close button rather than ⌘W,
    /// which closes whichever window is key and once closed the main window
    /// in Pondscroll.
    @discardableResult
    @MainActor
    static func closeSettings(in app: XCUIApplication) -> Bool {
        #if os(macOS)
        let window = app.windows["Settings"]
        if window.exists {
            window.buttons[XCUIIdentifierCloseWindow].click()
        }
        #else
        let done = app.buttons["settings.done"].firstMatch
        if done.exists { done.tapOrClick() }
        #endif
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element("settings.root", in: app)
        )
        return XCTWaiter.wait(for: [gone], timeout: 10) == .completed
    }
}

extension XCUIElement {
    /// What the element says, on either platform. UIKit puts a `Text`'s words
    /// in `label`; AppKit puts a `StaticText`'s in `value` and leaves the label
    /// empty (seen on macOS 27, #5).
    @MainActor
    var text: String {
        if !label.isEmpty { return label }
        return (value as? String) ?? ""
    }

    /// The one way this target presses a control: a click on macOS and a tap
    /// everywhere else. Since macOS 27, `tap()` on the Mac is a touch event
    /// the app's controls ignore, so the press is silently lost (Pondscroll
    /// #83).
    @MainActor
    func tapOrClick() {
        #if os(macOS)
        click()
        #else
        tap()
        #endif
    }
}
