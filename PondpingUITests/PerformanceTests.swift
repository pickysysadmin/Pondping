//
//  PerformanceTests.swift
//  PondpingUITests
//

import XCTest

/// The UI side of #17's performance pass, against a 10,000-message topic
/// (`-PondpingUITestFixtureLarge`). Adapted from Pondscroll's
/// `PerformanceTests`.
///
/// **What these numbers are and aren't.** XCUITest drives the app across a
/// process boundary, and a synthesized swipe costs far more in the harness than
/// the app spends drawing, so these aren't frame rates. They're tripwires with
/// generous ceilings, for the mistakes that make a list stop being cheap: a
/// `List` that stopped being lazy, a fetch that stopped being limited, a reload
/// per row. Every run prints its timings, so drift shows before a ceiling is
/// hit. The baselines, per device, are in
/// `docs/notes/16-accessibility-and-performance.md`, and the store's own
/// timings are in `PondpingTests/PerformanceTests`.
///
/// `GENTLE=1` skips this class: its ceilings assume a machine at full speed.
nonisolated final class PerformanceTests: XCTestCase {

    static let largeTopic = "firehose-Zt8w"
    static let largeTitle = "Firehose"

    override func setUp() {
        continueAfterFailure = false
    }

    /// From the sidebar to the first rows of the large topic.
    @MainActor
    func testOpeningTheLargeTopicStaysResponsive() {
        let app = launchLarge()
        UITest.showSidebar(in: app)
        let row = UITest.element("sidebar.topic.\(Self.largeTopic)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 20))

        let elapsed = time {
            row.tapOrClick()
            XCTAssertTrue(UITest.waitForPane2(title: Self.largeTitle, in: app, timeout: 20))
            XCTAssertTrue(firstRow(in: app).waitForExistence(timeout: 20), "the large topic showed no rows")
        }
        report("open the large topic", seconds: elapsed, over: 1)
        XCTAssertLessThan(elapsed, 15, "opening the large topic took \(seconds(elapsed))")
    }

    /// Twelve swipes down the large topic and twelve back up.
    @MainActor
    func testScrollingTheLargeTopicStaysResponsive() {
        let app = launchLarge()
        XCTAssertTrue(UITest.select("sidebar.topic.\(Self.largeTopic)", expectingTitle: Self.largeTitle, in: app))
        XCTAssertTrue(firstRow(in: app).waitForExistence(timeout: 20))

        let list = UITest.element("messages.root", in: app)
        let swipes = 12
        let down = time { for _ in 0..<swipes { UITest.scroll(list, towardsEnd: true) } }
        // A lazy list only builds the rows it reaches, so a row from deep in
        // the page is the proof the scroll went somewhere.
        XCTAssertFalse(UITest.element("messages.row.\(id(0))", in: app).isHittable, "the list never scrolled")
        let up = time { for _ in 0..<swipes { UITest.scroll(list, towardsEnd: false) } }

        report("scroll down", seconds: down, over: swipes)
        report("scroll up", seconds: up, over: swipes)
        XCTAssertLessThan(down / Double(swipes), 5, "scrolling down cost \(seconds(down / Double(swipes))) a swipe")
        XCTAssertLessThan(up / Double(swipes), 5, "scrolling up cost \(seconds(up / Double(swipes))) a swipe")
    }

    /// Past the newest 500 into the next page (#23): flings down the large
    /// topic until a row from the second page is drawn. Rows near the end of
    /// the first page fetch it, so the list carries on rather than stopping.
    ///
    /// **Opt-in.** About 50 s on the iPhone simulator, for a feature few
    /// readers reach, so `scripts/run-tests.sh` skips it unless `DEEP=1` or
    /// `ONLY` names it. Run it when the list, its loading or its paging
    /// changes.
    @MainActor
    func testScrollingPastTheFirstPageLoadsOlderMessages() {
        let app = launchLarge()
        XCTAssertTrue(UITest.select("sidebar.topic.\(Self.largeTopic)", expectingTitle: Self.largeTitle, in: app))
        XCTAssertTrue(firstRow(in: app).waitForExistence(timeout: 20))

        let list = UITest.element("messages.root", in: app)
        // Any row from index 500 on: a fling can carry one particular row past
        // before it's looked for.
        let deep = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier MATCHES %@", #"messages\.row\.fx6m([5-9][0-9]{2}|[0-9]{4})"#)
        ).firstMatch
        var flings = 0
        let elapsed = time {
            while !deep.exists, flings < 80 {
                fling(list)
                flings += 1
            }
        }
        XCTAssertTrue(deep.waitForExistence(timeout: 10), "no row past the first page after \(flings) flings")
        report("fling past the first page", seconds: elapsed, over: flings)
        XCTAssertLessThan(elapsed / Double(flings), 5, "a fling cost \(seconds(elapsed / Double(flings)))")
    }

    /// Unread (every topic), the large topic, and a small one, three times
    /// round. Each switch re-runs the page fetch and the unread counts.
    @MainActor
    func testSwitchingScopesStaysResponsive() {
        let app = launchLarge()
        let scopes = [
            ("sidebar.row.all", "Unread"),
            ("sidebar.topic.\(Self.largeTopic)", Self.largeTitle),
            ("sidebar.topic.\(UITest.Fixture.renamedTopic)", UITest.Fixture.renamedTitle),
        ]
        var switches = 0
        let elapsed = time {
            for _ in 0..<3 {
                for (identifier, title) in scopes where UITest.select(identifier, expectingTitle: title, in: app) {
                    switches += 1
                }
            }
        }
        XCTAssertEqual(switches, 9, "some scope switches never happened")
        report("scope switch", seconds: elapsed, over: switches)
        XCTAssertLessThan(elapsed / Double(switches), 10, "a scope switch cost \(seconds(elapsed / Double(switches)))")
    }

    /// Opening a message in the large topic and going back, four times. Each
    /// open marks the message read and reloads the list and the counts.
    @MainActor
    func testOpeningAndClosingAMessageStaysResponsive() {
        let app = launchLarge()
        XCTAssertTrue(UITest.select("sidebar.topic.\(Self.largeTopic)", expectingTitle: Self.largeTitle, in: app))
        XCTAssertTrue(firstRow(in: app).waitForExistence(timeout: 20))

        let rounds = 4
        var opened = 0
        let elapsed = time {
            for round in 0..<rounds {
                let row = UITest.element("messages.row.\(id(round))", in: app)
                guard row.waitForExistence(timeout: 10) else { continue }
                row.tapOrClick()
                guard UITest.element("detail.body", in: app).waitForExistence(timeout: 15) else { continue }
                guard UITest.goBack(in: app) else { continue }
                opened += 1
            }
        }
        XCTAssertEqual(opened, rounds, "some round trips never completed")
        report("open and close a message", seconds: elapsed, over: opened)
        XCTAssertLessThan(elapsed / Double(opened), 15, "a round trip cost \(seconds(elapsed / Double(opened)))")
    }

    // MARK: - Helpers

    /// A fast scroll, to cover hundreds of rows in a few gestures.
    @MainActor
    private func fling(_ list: XCUIElement) {
        #if os(macOS)
        list.scroll(byDeltaX: 0, deltaY: -4_000)
        #else
        // `swipeUp(velocity: .fast)` moved about seven rows a gesture. A
        // drag released at speed carries on under its own momentum.
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        start.press(forDuration: 0.01, thenDragTo: end, withVelocity: XCUIGestureVelocity(8_000), thenHoldForDuration: 0)
        #endif
    }

    @MainActor
    private func launchLarge() -> XCUIApplication {
        UITest.launch(UITest.seeded, extra: ["-PondpingUITestFixtureLarge"])
    }

    /// `UITestFixture.messageID(topicIndex:index:)` for the large topic,
    /// which comes after the base topics and the last-read topic.
    private func id(_ index: Int) -> String {
        "fx6m\(index)"
    }

    @MainActor
    private func firstRow(in app: XCUIApplication) -> XCUIElement {
        UITest.element("messages.row.\(id(0))", in: app)
    }

    @MainActor
    private func time(_ work: () -> Void) -> TimeInterval {
        let start = Date()
        work()
        return Date().timeIntervalSince(start)
    }

    private func seconds(_ value: TimeInterval) -> String {
        String(format: "%.2f s", value)
    }

    private func report(_ what: String, seconds elapsed: TimeInterval, over count: Int) {
        print("[Pondping perf] \(what): \(seconds(elapsed)) over \(count) (\(seconds(elapsed / Double(count))) each)")
    }
}
