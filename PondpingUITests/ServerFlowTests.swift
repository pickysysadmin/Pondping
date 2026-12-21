//
//  ServerFlowTests.swift
//  PondpingUITests
//

import XCTest

/// Adding a server and subscribing (#6). A UI-test launch talks to
/// `OfflineNtfyAPI`, never the network, so these pass without a server.
nonisolated final class ServerFlowTests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    /// From a fresh install: the empty state's button, the add-server sheet,
    /// then the subscribe sheet, ending with the topic in the sidebar.
    @MainActor
    func testAddServerThenSubscribe() {
        let app = UITest.launch(UITest.base)

        let addServer = UITest.element("sidebar.empty.addServer", in: app)
        XCTAssertTrue(addServer.waitForExistence(timeout: 10), "a fresh install offers to add a server")
        addServer.tapOrClick()

        let address = UITest.element("addServer.address", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        UITest.type("ntfy.example.com", into: address)
        UITest.element("addServer.add", in: app).tapOrClick()

        let pushDone = UITest.element("pushSetup.done", in: app)
        XCTAssertTrue(pushDone.waitForExistence(timeout: 10), "a self-hosted server goes on to Instant Push (#13)")
        pushDone.tapOrClick()

        let subscribe = UITest.element("sidebar.empty.subscribe", in: app)
        XCTAssertTrue(subscribe.waitForExistence(timeout: 10), "the server is added and has no topics yet")
        subscribe.tapOrClick()

        let topic = UITest.element("subscribe.topic", in: app)
        XCTAssertTrue(topic.waitForExistence(timeout: 5))
        UITest.type("alerts", into: topic)
        UITest.element("subscribe.submit", in: app).tapOrClick()

        XCTAssertTrue(
            UITest.element("sidebar.topic.alerts", in: app).waitForExistence(timeout: 10),
            "the new topic appears under its server"
        )
        XCTAssertFalse(UITest.element("sidebar.noInstantPush", in: app).exists,
                       "a self-hosted server isn't labelled as lacking push")
    }

    #if os(iOS)
    /// iOS offers to save the token, from its secure field, once the form has
    /// gone, and the offer covers the sheet: a sheet or an alert, depending on
    /// the device and the screen. Returns whether it came up.
    @MainActor
    @discardableResult
    private func dismissSavePasswordOffer(in app: XCUIApplication) -> Bool {
        let notNow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Save Password?'")).firstMatch
            .buttons["Not Now"]
        guard notNow.waitForExistence(timeout: 5) else { return false }
        // Again if it's still there: a tap while it fades in is ignored.
        for _ in 0..<3 where notNow.exists {
            notNow.tapOrClick()
            if UITest.waitForGone(notNow, timeout: 3) { break }
        }
        XCTAssertFalse(notNow.exists, "Not Now closes the offer")
        return true
    }
    #endif

    /// Adding a server with a sign-in offers the account's saved topics on
    /// that server (#79), all ticked, leaving out one on another server.
    /// Only what's still ticked is subscribed, and the server's menu offers
    /// the rest later.
    @MainActor
    func testImportFromAccount() {
        let app = UITest.launch(UITest.base, extra: [UITest.account])

        let addServer = UITest.element("sidebar.empty.addServer", in: app)
        XCTAssertTrue(addServer.waitForExistence(timeout: 10))
        addServer.tapOrClick()
        let address = UITest.element("addServer.address", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        UITest.type("ntfy.example.com", into: address)
        UITest.choose("Access Token", in: "addServer.auth", app: app)
        UITest.type("tk_test", into: UITest.element("addServer.token", in: app))
        UITest.element("addServer.add", in: app).tapOrClick()

        let backups = UITest.element("importTopics.row.backups", in: app)
        XCTAssertTrue(backups.waitForExistence(timeout: 10), "a signed-in add offers the account's topics")
        XCTAssertTrue(UITest.element("importTopics.row.alerts", in: app).exists)
        XCTAssertTrue(UITest.element("importTopics.row.deploys", in: app).exists)
        XCTAssertFalse(UITest.element("importTopics.row.elsewhere", in: app).exists,
                       "a topic on another server isn't offered")
        XCTAssertTrue(UITest.element("importTopics.elsewhere", in: app).exists, "and the sheet says one was left out")
        XCTAssertTrue(backups.isSelected, "every topic starts ticked")

        #if os(iOS)
        // Usually here, sometimes not until the next screen (#94).
        let offerDismissed = dismissSavePasswordOffer(in: app)
        #endif
        backups.tapOrClick()
        XCTAssertFalse(backups.isSelected)
        UITest.element("importTopics.submit", in: app).tapOrClick()

        let pushDone = UITest.element("pushSetup.done", in: app)
        XCTAssertTrue(pushDone.waitForExistence(timeout: 10), "then Instant Push, as for any self-hosted server")
        #if os(iOS)
        if !offerDismissed { dismissSavePasswordOffer(in: app) }
        #endif
        // Hittable, not only there: it exists while the push to it is still
        // animating, and a tap then has no point to land on.
        XCTAssertTrue(UITest.waitForHittable(pushDone), "Done can be tapped")
        pushDone.tapOrClick()
        XCTAssertTrue(UITest.waitForGone(pushDone), "Done closes the sheet")

        XCTAssertTrue(UITest.element("sidebar.topic.alerts", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(UITest.element("sidebar.topic.deploys", in: app).exists)
        XCTAssertFalse(UITest.element("sidebar.topic.backups", in: app).exists, "an unticked topic isn't subscribed")

        UITest.showSidebar(in: app)
        #if os(macOS)
        UITest.element("sidebar.server.ntfy.example.com", in: app).rightClick()
        #else
        let menu = UITest.element("sidebar.serverMenu.ntfy.example.com", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tapOrClick()
        #endif
        let importItem = UITest.element("sidebar.importTopics", in: app)
        XCTAssertTrue(importItem.waitForExistence(timeout: 5), "a signed-in server's menu offers the import")
        importItem.tapOrClick()

        XCTAssertTrue(backups.waitForExistence(timeout: 10), "the topic left out is still offered")
        XCTAssertFalse(UITest.element("importTopics.row.alerts", in: app).exists, "a subscribed one isn't")
        UITest.element("importTopics.cancel", in: app).tapOrClick()
    }

    /// The random-name button fills a valid topic in.
    @MainActor
    func testSuggestRandomTopicName() {
        let app = UITest.launch()
        let add = UITest.element("sidebar.add", in: app)
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tapOrClick()
        UITest.element("sidebar.subscribe", in: app).tapOrClick()

        let random = UITest.element("subscribe.random", in: app)
        XCTAssertTrue(random.waitForExistence(timeout: 5))
        random.tapOrClick()

        let topic = UITest.element("subscribe.topic", in: app)
        let value = (topic.value as? String) ?? ""
        XCTAssertEqual(value.count, 20, "a 20-character random name, got \(value)")
        XCTAssertTrue(UITest.element("subscribe.submit", in: app).isEnabled)
        UITest.element("subscribe.cancel", in: app).tapOrClick()
    }

    /// The fixture has ntfy.sh topics, whose section says they get no
    /// instant push (#20).
    @MainActor
    func testNtfyShIsLabelled() {
        let app = UITest.launch()
        XCTAssertTrue(
            UITest.element("sidebar.noInstantPush", in: app).waitForExistence(timeout: 10),
            "ntfy.sh's section carries the no-instant-push label"
        )
    }
}
