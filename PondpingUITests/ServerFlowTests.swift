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
        address.tapOrClick()
        address.typeText("ntfy.example.com")
        UITest.element("addServer.add", in: app).tapOrClick()

        let pushDone = UITest.element("pushSetup.done", in: app)
        XCTAssertTrue(pushDone.waitForExistence(timeout: 10), "a self-hosted server goes on to Instant Push (#13)")
        pushDone.tapOrClick()

        let subscribe = UITest.element("sidebar.empty.subscribe", in: app)
        XCTAssertTrue(subscribe.waitForExistence(timeout: 10), "the server is added and has no topics yet")
        subscribe.tapOrClick()

        let topic = UITest.element("subscribe.topic", in: app)
        XCTAssertTrue(topic.waitForExistence(timeout: 5))
        topic.tapOrClick()
        topic.typeText("alerts")
        UITest.element("subscribe.submit", in: app).tapOrClick()

        XCTAssertTrue(
            UITest.element("sidebar.topic.alerts", in: app).waitForExistence(timeout: 10),
            "the new topic appears under its server"
        )
        XCTAssertFalse(UITest.element("sidebar.noInstantPush", in: app).exists,
                       "a self-hosted server isn't labelled as lacking push")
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
