//
//  LiveServerTests.swift
//  PondpingUITests
//

import XCTest

/// #6's first acceptance check, against a real ntfy server: a message
/// published while the app is open appears without a refresh.
///
/// **Skipped unless a server is configured.** The server, topic and
/// credentials come from the environment, never from this file, because the
/// repository is meant to go public. Put them in the gitignored `.env`
/// (`docs/notes/05-sync.md` lists the names) and run:
///
/// ```sh
/// set -a; source .env; set +a
/// xcodebuild test -scheme Pondping -destination 'platform=macOS' \
///   -only-testing:PondpingUITests/LiveServerTests
/// ```
///
/// xcodebuild hands a `TEST_RUNNER_<NAME>` variable to the runner as
/// `<NAME>`, so `.env` sets the prefixed form.
///
/// The app runs with `-PondpingLiveNetwork`: a real `NtfyClient`, but the
/// in-memory store and the ephemeral credential store of any UI-test launch,
/// so nothing is left in the Keychain or on disk. The relaunch test keeps a
/// store and a test Keychain item between its launches, and removes both at
/// the end. **Each test publishes one message** to the topic, so point it at
/// a topic that can take test messages.
nonisolated final class LiveServerTests: XCTestCase {

    private struct Config {
        let server: String
        let topic: String
        let username: String?
        let password: String?
        let token: String?

        init?(_ environment: [String: String]) {
            guard let server = environment["PONDPING_LIVE_SERVER"], !server.isEmpty,
                  let topic = environment["PONDPING_LIVE_TOPIC"], !topic.isEmpty else { return nil }
            self.server = server
            self.topic = topic
            username = environment["PONDPING_LIVE_USERNAME"].flatMap { $0.isEmpty ? nil : $0 }
            password = environment["PONDPING_LIVE_PASSWORD"].flatMap { $0.isEmpty ? nil : $0 }
            token = environment["PONDPING_LIVE_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        }

        var authorization: String? {
            if let token { return "Bearer \(token)" }
            if let username, let password {
                return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
            }
            return nil
        }
    }

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPublishedMessageArrivesLive() async throws {
        let config = try Self.requireConfig()
        let app = UITest.launch(UITest.base, extra: [Self.liveNetwork])
        let row = addServerAndSubscribe(config, in: app)
        await waitForLive(config, in: app)
        // Give the first catch-up time to land, so the count is settled.
        let before = await settledUnreadCount(of: row)

        // Live before publishing, so the message can only come by the stream:
        // nothing polls again once the first catch-up is done.
        try await publish(config, note: "live delivery")

        let arrived = await eventually(timeout: 20) { Self.unreadCount(in: row.text) == before + 1 }
        XCTAssertTrue(
            arrived,
            "the published message should arrive live: unread went from \(before) to \(Self.unreadCount(in: row.text))"
        )
    }

    /// #6's second acceptance check: a message published while the app isn't
    /// running is fetched when it starts again.
    ///
    /// The app keeps a real store file and Keychain item between the launches
    /// (`-PondpingLiveStore`, in its own Caches folder and under a test-only
    /// Keychain service), so the relaunch finds the subscription and its
    /// `since=` marker the way the shipping app would. The first launch resets
    /// both, and a last launch resets them again, so nothing is left behind.
    @MainActor
    func testMissedMessageArrivesAfterRelaunch() async throws {
        let config = try Self.requireConfig()
        let persistent = [Self.liveNetwork, Self.liveStore]
        addTeardownBlock { @MainActor in
            // Wipe the store file and the test Keychain item. A reset-only
            // launch runs in memory, so it makes no new file.
            UITest.launch(UITest.base, extra: [Self.liveNetwork, Self.liveStoreReset]).terminate()
            // Prove the wipe: on the persistent store again, there's nothing.
            let check = UITest.launch(UITest.base, extra: persistent)
            XCTAssertTrue(
                UITest.element("sidebar.empty.addServer", in: check).waitForExistence(timeout: 10),
                "after the reset, the persistent store should be empty"
            )
            check.terminate()
            // That launch made an empty store file. Remove it too.
            UITest.launch(UITest.base, extra: [Self.liveNetwork, Self.liveStoreReset]).terminate()
        }

        // First launch: subscribe and let it catch up.
        let first = UITest.launch(UITest.base, extra: persistent + [Self.liveStoreReset])
        let firstRow = addServerAndSubscribe(config, in: first)
        await waitForLive(config, in: first)
        let before = await settledUnreadCount(of: firstRow)
        first.terminate()

        // Published while nothing is listening.
        try await publish(config, note: "relaunch catch-up")

        // Relaunch. Nothing is added: the topic comes back from the store.
        let second = UITest.launch(UITest.base, extra: persistent)
        let row = UITest.element("sidebar.topic.\(config.topic)", in: second)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the subscription should survive the relaunch")
        let arrived = await eventually(timeout: 30) { Self.unreadCount(in: row.text) == before + 1 }
        XCTAssertTrue(
            arrived,
            "the missed message should be fetched after the relaunch: unread went from \(before) to \(Self.unreadCount(in: row.text))"
        )
        // And it got there over a working connection, with the stored token.
        await waitForLive(config, in: second)
        second.terminate()
    }

    // MARK: - Flow

    nonisolated private static let liveNetwork = "-PondpingLiveNetwork"
    nonisolated private static let liveStore = "-PondpingLiveStore"
    nonisolated private static let liveStoreReset = "-PondpingLiveStoreReset"

    private static func requireConfig() throws -> Config {
        guard let config = Config(ProcessInfo.processInfo.environment) else {
            throw XCTSkip("No live server configured (PONDPING_LIVE_SERVER, PONDPING_LIVE_TOPIC).")
        }
        return config
    }

    /// Adds the server and subscribes, through the real sheets, from an empty
    /// store. Returns the topic's sidebar row.
    @MainActor
    private func addServerAndSubscribe(_ config: Config, in app: XCUIApplication) -> XCUIElement {
        let addServer = UITest.element("sidebar.empty.addServer", in: app)
        XCTAssertTrue(addServer.waitForExistence(timeout: 10), "the app should start with no servers")
        addServer.tapOrClick()
        type(config.server, into: "addServer.address", app: app)

        if let token = config.token {
            choose("Access Token", in: "addServer.auth", app: app)
            type(token, into: "addServer.token", app: app)
        } else if let username = config.username, let password = config.password {
            choose("Username & Password", in: "addServer.auth", app: app)
            type(username, into: "addServer.username", app: app)
            type(password, into: "addServer.password", app: app)
        }
        UITest.element("addServer.add", in: app).tapOrClick()

        let subscribe = UITest.element("sidebar.empty.subscribe", in: app)
        if !subscribe.waitForExistence(timeout: 20) {
            let problem = UITest.element("addServer.problem", in: app)
            XCTFail("the server wasn't added: \(problem.exists ? problem.text : "no problem shown")")
        }
        subscribe.tapOrClick()
        type(config.topic, into: "subscribe.topic", app: app)
        UITest.element("subscribe.submit", in: app).tapOrClick()

        let row = UITest.element("sidebar.topic.\(config.topic)", in: app)
        if !row.waitForExistence(timeout: 20) {
            let error = UITest.element("subscribe.error", in: app)
            XCTFail("the topic wasn't added: \(error.exists ? error.text : "no error shown")")
        }
        return row
    }

    /// Waits for the server's header to read "<host>, Live".
    @MainActor
    private func waitForLive(_ config: Config, in app: XCUIApplication) async {
        // As the sidebar shows it: the host, plus the port when one was given.
        let components = URLComponents(string: config.server)
        let bareHost = components?.host ?? config.server
        let host = components?.port.map { "\(bareHost):\($0)" } ?? bareHost
        let header = UITest.element("sidebar.server.\(host)", in: app)
        let wentLive = await eventually(timeout: 20) { header.exists && header.text == "\(host), Live" }
        if !wentLive {
            print("[LiveServerTests] sidebar:\n\(UITest.element("sidebar.root", in: app).debugDescription)")
        }
        XCTAssertTrue(
            wentLive,
            "the server's stream should go live, got '\(header.exists ? header.text : "no header")'"
        )
    }

    // MARK: - Helpers

    /// Sends one message, the way `curl -d … <server>/<topic>` would.
    private func publish(_ config: Config, note: String) async throws {
        var request = URLRequest(url: URL(string: "\(config.server)/\(config.topic)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("Pondping \(note) test \(UUID().uuidString.prefix(8)). Safe to ignore.".utf8)
        request.setValue("Pondping test", forHTTPHeaderField: "Title")
        request.setValue("low", forHTTPHeaderField: "Priority")
        if let authorization = config.authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertEqual(status, 200, "publishing should succeed")
    }

    /// "Topic, 3 unread" → 3. No count means none unread.
    nonisolated private static func unreadCount(in label: String) -> Int {
        guard let range = label.range(of: #"(\d[\d,]*) unread"#, options: .regularExpression) else { return 0 }
        let digits = label[range].filter(\.isNumber)
        return Int(digits) ?? 0
    }

    /// The count once it has stopped changing for a second.
    @MainActor
    private func settledUnreadCount(of row: XCUIElement) async -> Int {
        var last = Self.unreadCount(in: row.text)
        for _ in 0..<10 {
            try? await Task.sleep(for: .seconds(1))
            let now = Self.unreadCount(in: row.text)
            if now == last { return now }
            last = now
        }
        return last
    }

    @MainActor
    private func eventually(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return condition()
    }

    @MainActor
    private func type(_ text: String, into identifier: String, app: XCUIApplication) {
        let field = UITest.element(identifier, in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "\(identifier) should exist")
        field.tapOrClick()
        field.typeText(text)
    }

    /// Picks an option from a menu-style `Picker`: a pop-up button on the
    /// Mac, a menu of buttons on iOS.
    @MainActor
    private func choose(_ option: String, in identifier: String, app: XCUIApplication) {
        let picker = UITest.element(identifier, in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tapOrClick()
        #if os(macOS)
        let item = app.menuItems[option]
        #else
        let item = app.buttons[option]
        #endif
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the \(option) option should be offered")
        item.tapOrClick()
    }
}
