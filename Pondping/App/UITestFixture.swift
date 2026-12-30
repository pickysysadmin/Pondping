//
//  UITestFixture.swift
//  Pondping
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import UserNotifications

/// A deterministic store for XCUITest, seeded at launch behind a second launch
/// argument (#4). Adapted from Pondscroll's `UITestFixture`.
///
/// UI tests never talk to a real ntfy server: a shared dev topic would change
/// under the tests, need un-marking after every run, and fail offline. So the
/// corpus is generated here, and decoded through the *same* path a real
/// response takes (`JSONDecoder` → `NtfyMessage` → `upsert`), so the fixture
/// can't drift from the mapping the app actually runs.
///
/// **Not `#if DEBUG`.** The launch argument is the guard, and no shipped build
/// passes it. A `DEBUG`-only seeder would make a Release UI-test run launch
/// empty and fail for a reason that looks like an app bug.
///
/// Dates are relative to launch and all in the past. Which of them fall on
/// today and which on yesterday therefore depends on the time of day the suite
/// runs, and so does where the day headings sit. A test that cares pins that
/// with `clockArgument` (#128).
enum UITestFixture {

    /// Passed alongside `AppEnvironment.uiTestingArgument`, never instead of it.
    static let argument = "-PondpingUITestFixture"

    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument)
    }

    /// Adds `lastReadTopic` to the corpus (#8). A separate argument so the
    /// base corpus, whose counts the sidebar tests rely on, doesn't change.
    static let lastReadArgument = "-PondpingUITestFixtureLastRead"

    static var isLastReadRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(lastReadArgument)
    }

    /// Marks Backups as having missed messages (#109). Its own argument, so
    /// the notice isn't in every other test's list.
    static let missedArgument = "-PondpingUITestFixtureMissed"

    static var isMissedRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(missedArgument)
    }

    /// Gives the self-hosted server a slow catch-up (#111), for its line in
    /// Settings. The offline API never catches up, so nothing replaces it.
    static let slowArgument = "-PondpingUITestFixtureSlow"

    static var isSlowRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(slowArgument)
    }

    /// Adds `largeTopic`, 10,000 messages, for #17's performance tests. Its
    /// own argument, because seeding it takes a few seconds that no other
    /// test should pay.
    static let largeArgument = "-PondpingUITestFixtureLarge"

    static var isLargeRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(largeArgument)
    }

    /// Followed by a number of blank lines to add to the body of the message
    /// with the `http` actions, which moves its buttons down the page: under
    /// Send Request, for a double click (#129). Scrolling can't do it, because
    /// nothing is below the buttons.
    static let actionLinesArgument = "-PondpingUITestFixtureActionLines"

    static var actionLines: Int {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: actionLinesArgument), flag + 1 < arguments.count,
              let lines = Int(arguments[flag + 1])
        else { return 0 }
        return min(max(lines, 0), 100)
    }

    /// Followed by a link. The message with the `http` actions then has one
    /// `view` action instead, which opens it, with a label long enough to
    /// reach under the button bar of a sheet: the publisher chooses the label,
    /// and so where a double click lands (#135).
    static let viewActionArgument = "-PondpingUITestFixtureViewAction"

    static var viewActionLink: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: viewActionArgument), flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }

    /// Followed by a number of seconds after the last midnight. The corpus is
    /// then dated back from that moment instead of from launch (#128), so the
    /// day headings land on the same rows whatever time the suite runs. Only
    /// the dates move: the app's own clock still names the days. Keep it at
    /// 60 or less, the newest message's age, or just after midnight the newest
    /// messages are in the future and get limited as they're stored (#116).
    ///
    /// - `60`: the newest message is today, at midnight, and the rest are
    ///   yesterday or older, as the list looks shortly after midnight.
    /// - `0`: the newest is yesterday, so one day fills the first screen.
    static let clockArgument = "-PondpingUITestFixtureSinceMidnight"

    /// The moment the corpus is dated back from: launch, or what
    /// `clockArgument` asks for.
    static func clock(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Date {
        guard let flag = arguments.firstIndex(of: clockArgument), flag + 1 < arguments.count,
              let seconds = TimeInterval(arguments[flag + 1])
        else { return now }
        return calendar.startOfDay(for: now).addingTimeInterval(seconds)
    }

    /// Followed by a fixture ntfy id (`fx5m3`). After seeding, the app opens
    /// that message as a notification tap would (`AppEnvironment.open`, #8).
    static let deepLinkArgument = "-PondpingUITestDeepLink"

    /// Followed by a fixture ntfy id. After seeding, the app posts a real
    /// local notification for that message, a few seconds out, for the test
    /// to tap on Springboard (#25). `deepLinkArgument` goes straight to the
    /// handler, so it never covered the delegate or the system's tap.
    static let notifyArgument = "-PondpingUITestNotify"

    static var isNotifyRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(notifyArgument)
    }

    /// Long enough for the test to answer the permission alert and go home.
    static let notifyDelay: TimeInterval = 10

    // MARK: - Shape

    struct FixtureTopic {
        let server: String
        let topic: String
        let displayName: String?
        let isMuted: Bool
        let messageCount: Int
        /// The topic's own Delete Messages After (#64), so the accessibility
        /// audit sees a row with both the mute and the retention icon.
        var retention: MessageRetention? = nil
    }

    /// A self-hosted server with a port (ports are kept as typed, #3) and
    /// ntfy.sh, which the sidebar labels as having no instant push (#6). One
    /// topic is renamed and one muted, and one has no messages, for the
    /// sidebar's empty case. The muted topic also has its own retention
    /// (#64): a month, longer than anything #11's tests pick globally, so it
    /// only ever keeps more of that topic, and no test counts its messages.
    static let topics: [FixtureTopic] = [
        FixtureTopic(server: "https://ntfy.pond.example:8443", topic: "backups-7Qx2", displayName: "Backups", isMuted: false, messageCount: 24),
        FixtureTopic(server: "https://ntfy.pond.example:8443", topic: "home-alerts-k9", displayName: nil, isMuted: false, messageCount: 12),
        FixtureTopic(server: "https://ntfy.pond.example:8443", topic: "ci-builds", displayName: "CI", isMuted: true, messageCount: 8, retention: .oneMonth),
        FixtureTopic(server: "https://ntfy.sh", topic: "pondping-fixture-public", displayName: nil, isMuted: false, messageCount: 6),
        FixtureTopic(server: "https://ntfy.sh", topic: "quiet-topic", displayName: nil, isMuted: false, messageCount: 0),
    ]

    /// #8's acceptance case: 50 messages, the oldest 40 read and the marker
    /// on the newest of those, so 10 are new since the reader last read.
    static let lastReadTopic = FixtureTopic(server: "https://ntfy.pond.example:8443", topic: "reading-x4Lp", displayName: "Reading", isMuted: false, messageCount: 50)
    static let lastReadNewCount = 10
    /// Its index for `messageID(topicIndex:index:)`, after the base topics.
    static var lastReadTopicIndex: Int { topics.count }

    /// #17's large topic: 10,000 messages two hours apart, the oldest quarter
    /// read. No attachments, so the downloader has nothing to queue while a
    /// performance test is timing the list.
    static let largeTopic = FixtureTopic(server: "https://ntfy.pond.example:8443", topic: "firehose-Zt8w", displayName: "Firehose", isMuted: false, messageCount: 10_000)
    static var largeTopicIndex: Int { topics.count + 1 }

    static var serverCount: Int { Set(topics.map(\.server)).count }
    static var messageCount: Int { topics.map(\.messageCount).reduce(0, +) }

    /// The oldest quarter of each topic is read, so unread and all views differ
    /// and mark-all-read has something to do.
    static func readCount(for topic: FixtureTopic) -> Int { topic.messageCount / 4 }
    static var unreadCount: Int { topics.map { $0.messageCount - readCount(for: $0) }.reduce(0, +) }

    /// The ntfy id a fixture message gets. Deterministic, so a UI test can
    /// address a row without transcribing a random id.
    static func messageID(topicIndex: Int, index: Int) -> String {
        "fx\(topicIndex)m\(index)"
    }

    // MARK: - Seeding

    /// Replaces nothing, so call it on an empty store, which the in-memory UI
    /// test container always is. Calling it twice is harmless: servers and
    /// subscriptions are found again, and messages dedupe.
    /// #10's cases, all in the Backups topic (index 0) and `home-alerts-k9`
    /// (index 1), on the attachment rows (`index % 6 == 3`):
    ///
    /// - `fx0m3` is downloaded, and its server copy has expired. It must still
    ///   show its image: #10's acceptance case.
    /// - `fx0m15` has expired with no local copy, the only case that says
    ///   "Expired".
    /// - `fx1m3` is an external link, which waits for a tap.
    /// - `fx0m9` is a downloaded text file that is the message, in the
    ///   markdown Apprise writes (#147).
    static let downloadedAttachmentID = messageID(topicIndex: 0, index: 3)
    static let expiredAttachmentID = messageID(topicIndex: 0, index: 15)
    static let markdownAttachmentID = messageID(topicIndex: 0, index: 9)
    static let externalAttachmentID = messageID(topicIndex: 1, index: 3)
    static let externalAttachmentHost = "files.elsewhere.example"
    /// The one message with an `http` action, after its `view` action (#108).
    static let httpActionID = messageID(topicIndex: 0, index: 2)

    static func seed(into store: SwiftDataStore, files: AttachmentFiles? = nil, now: Date = clock()) async {
        do {
            let decoder = JSONDecoder()
            for (topicIndex, fixture) in topics.enumerated() {
                let url = try NtfyServerURL(fixture.server)
                let server = try await store.addServer(
                    url,
                    authKind: url.isNtfySH ? .none : .token,
                    usesRelay: !url.isNtfySH
                )
                let subscription = try await store.addSubscription(topic: fixture.topic, serverID: server.id)
                if let name = fixture.displayName {
                    try await store.rename(subscriptionID: subscription.id, to: name)
                }
                if fixture.isMuted {
                    try await store.setMuted(true, subscriptionID: subscription.id)
                }
                if let retention = fixture.retention {
                    try await store.setRetentionOverride(retention, subscriptionID: subscription.id)
                }

                let messages = try await upsertMessages(for: fixture, topicIndex: topicIndex, subscriptionID: subscription.id, into: store, decoder: decoder, now: now)

                let read = messages.prefix(readCount(for: fixture)).map {
                    MessageID(subscriptionID: subscription.id, ntfyID: $0.id)
                }
                try await store.setRead(Array(read), true)

                if topicIndex == 0, let files {
                    try await installDownloadedAttachments(subscriptionID: subscription.id, store: store, files: files)
                }
            }
        } catch {
            // A UI test whose fixture failed should fail on the missing rows,
            // with this line in the log saying why.
            // log-rule: UI-test launches only; a seed error from the in-memory fixture, no reader data.
            print("[Pondping] UI test fixture failed to seed: \(error)")
        }
    }

    /// Does what sync does when a server says it left messages out.
    static func noteMissedMessages(in store: SwiftDataStore, _ missed: MissedMessages) async {
        let subscriptions = (try? await store.subscriptions()) ?? []
        subscriptions.filter { $0.topic == topics[0].topic }.forEach { missed.note($0.id) }
    }

    /// Seeds `lastReadTopic` after `seed(into:)`. The marker is set through
    /// the store's own `advanceLastRead`, as opening that message would.
    static func seedLastReadTopic(into store: SwiftDataStore, now: Date = clock()) async {
        let fixture = lastReadTopic
        do {
            let server = try await store.addServer(try NtfyServerURL(fixture.server), authKind: .token, usesRelay: true)
            let subscription = try await store.addSubscription(topic: fixture.topic, serverID: server.id)
            try await store.rename(subscriptionID: subscription.id, to: fixture.displayName)
            let messages = try await upsertMessages(for: fixture, topicIndex: lastReadTopicIndex, subscriptionID: subscription.id, into: store, decoder: JSONDecoder(), now: now)
            let read = messages.prefix(fixture.messageCount - lastReadNewCount).map {
                MessageID(subscriptionID: subscription.id, ntfyID: $0.id)
            }
            try await store.setRead(Array(read), true)
            try await store.advanceLastRead(to: Array(read))
        } catch {
            // log-rule: UI-test launches only; a seed error from the in-memory fixture, no reader data.
            print("[Pondping] UI test last-read topic failed to seed: \(error)")
        }
    }

    /// Seeds `largeTopic` after `seed(into:)`, in the 500-message batches a
    /// catch-up poll arrives in.
    static func seedLargeTopic(into store: SwiftDataStore, now: Date = clock()) async {
        let fixture = largeTopic
        do {
            let server = try await store.addServer(try NtfyServerURL(fixture.server), authKind: .token, usesRelay: true)
            let subscription = try await store.addSubscription(topic: fixture.topic, serverID: server.id)
            try await store.rename(subscriptionID: subscription.id, to: fixture.displayName)
            let decoder = JSONDecoder()
            let indices = Array((0..<fixture.messageCount).reversed())
            var read: [MessageID] = []
            for start in stride(from: 0, to: indices.count, by: 500) {
                let messages = try indices[start..<min(start + 500, indices.count)].map { index in
                    try decoder.decode(NtfyMessage.self, from: Data(messageJSON(
                        topicIndex: largeTopicIndex, index: index, topic: fixture.topic, now: now, allowsAttachments: false
                    ).utf8))
                }
                try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
                if read.count < readCount(for: fixture) {
                    read += messages.prefix(readCount(for: fixture) - read.count).map {
                        MessageID(subscriptionID: subscription.id, ntfyID: $0.id)
                    }
                }
            }
            try await store.setRead(read, true)
        } catch {
            // log-rule: UI-test launches only; a seed error from the in-memory fixture, no reader data.
            print("[Pondping] UI test large topic failed to seed: \(error)")
        }
    }

    /// Writes a small generated PNG for `downloadedAttachmentID`, as if the
    /// downloader had fetched it before the server's copy expired, and the
    /// text file for `markdownAttachmentID`.
    private static func installDownloadedAttachments(subscriptionID: UUID, store: SwiftDataStore, files: AttachmentFiles) async throws {
        guard let png = generatedPNG() else { return }
        try await install(png, for: downloadedAttachmentID, subscriptionID: subscriptionID, store: store, files: files)
        // As Apprise sends a long one: the title as it is, then the escaped body.
        let text = #"""
        Pond report
        https://pond\.example/water\-level had a change\.

        \(changed\) The \*north\* sluice is open\.
        """#
        try await install(Data(text.utf8), for: markdownAttachmentID, subscriptionID: subscriptionID, store: store, files: files)
    }

    private static func install(
        _ data: Data, for ntfyID: String, subscriptionID: UUID, store: SwiftDataStore, files: AttachmentFiles
    ) async throws {
        let id = MessageID(subscriptionID: subscriptionID, ntfyID: ntfyID)
        guard let attachment = try await store.message(id: id)?.attachment else { return }
        let temporary = URL.temporaryDirectory.appending(path: "fixture-\(UUID().uuidString)")
        try data.write(to: temporary)
        let path = AttachmentFiles.relativePath(for: id, name: attachment.name.text, type: attachment.type)
        try files.install(temporary, at: path)
        try await store.setAttachmentLocalPath(path, id: id, attachmentURL: attachment.url)
    }

    /// A 320×200 image in two of the palette's greens, drawn rather than
    /// bundled so the fixture adds nothing to the app's resources.
    private static func generatedPNG() -> Data? {
        let width = 320, height = 200
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 0.20, green: 0.45, blue: 0.38, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.55, green: 0.78, blue: 0.62, alpha: 1))
        context.fillEllipse(in: CGRect(x: 110, y: 50, width: 100, height: 100))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Posts the notification `notifyArgument` asks for, built the way the
    /// extension builds a real one, so the tap carries the same `userInfo`.
    static func postRequestedNotification(in store: SwiftDataStore) async {
        guard let id = await target(of: notifyArgument, in: store),
              let message = try? await store.message(id: id),
              let subscription = try? await store.subscriptions().first(where: { $0.id == id.subscriptionID })
        else { return }
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        PushNotificationContent(message: message, subscription: subscription, badge: nil).apply(to: content)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: notifyDelay, repeats: false)
        try? await center.add(UNNotificationRequest(identifier: "uitest.notify", content: content, trigger: trigger))
    }

    /// The message `deepLinkArgument` names, if it's in the store.
    static func deepLinkTarget(in store: SwiftDataStore) async -> MessageID? {
        await target(of: deepLinkArgument, in: store)
    }

    /// The fixture message named after `argument`, if it's in the store.
    private static func target(of argument: String, in store: SwiftDataStore) async -> MessageID? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: argument), flag + 1 < arguments.count else { return nil }
        let ntfyID = arguments[flag + 1]
        // `fx<topic>m<index>`.
        guard ntfyID.hasPrefix("fx"), let m = ntfyID.firstIndex(of: "m"),
              let topicIndex = Int(ntfyID[ntfyID.index(ntfyID.startIndex, offsetBy: 2)..<m])
        else { return nil }
        let all = topics + [lastReadTopic]
        guard all.indices.contains(topicIndex),
              let subscription = try? await store.subscriptions().first(where: { $0.topic == all[topicIndex].topic })
        else { return nil }
        return MessageID(subscriptionID: subscription.id, ntfyID: ntfyID)
    }

    /// Oldest first, the order a poll returns them in, and returned that way.
    private static func upsertMessages(
        for fixture: FixtureTopic,
        topicIndex: Int,
        subscriptionID: UUID,
        into store: SwiftDataStore,
        decoder: JSONDecoder,
        now: Date
    ) async throws -> [NtfyMessage] {
        let messages = try (0..<fixture.messageCount).reversed().map { index in
            try decoder.decode(
                NtfyMessage.self,
                from: Data(messageJSON(topicIndex: topicIndex, index: index, topic: fixture.topic, now: now).utf8)
            )
        }
        try await store.upsert(messages, subscriptionID: subscriptionID, advancesSyncMarker: true)
        return messages
    }

    // MARK: - Payloads

    /// Index 0 is the newest. Messages are two hours apart, so the 24-message
    /// topic spans two days.
    ///
    /// Every string interpolated here is JSON-safe as written (no quotes,
    /// backslashes or newlines other than the escaped `\n`), which is what lets
    /// the payload be interpolated rather than encoded. Keep it that way.
    private static func messageJSON(topicIndex: Int, index: Int, topic: String, now: Date, allowsAttachments: Bool = true) -> String {
        let time = Int(now.timeIntervalSince1970) - (index * 7_200) - 60
        let id = messageID(topicIndex: topicIndex, index: index)
        let headline = headlines[(topicIndex * 7 + index) % headlines.count]
        var fields = [
            #""id":"\#(id)""#,
            #""time":\#(time)"#,
            #""event":"message""#,
            #""topic":"\#(topic)""#,
            #""title":"\#(headline)""#,
        ]

        // A spread of the features #7 renders, on predictable indices.
        switch allowsAttachments || index % 6 != 3 ? index % 6 : 4 {
        case 0:
            // `###` delimiters, because the heading's `"##` would close a
            // `#` or `##` string.
            fields.append(###""message":"## Summary\n\nAll **\###(index + 3)** jobs finished. See the [log](https://pond.example/log).""###)
            fields.append(#""content_type":"text/markdown""#)
        case 1:
            fields.append(#""message":"\#(bodies[index % bodies.count])""#)
            fields.append(#""priority":5"#)
            fields.append(#""tags":["warning","rotating_light","sluice","north-dam"]"#)
        case 2:
            let lines = id == httpActionID ? actionLines : 0
            let tail = lines > 0 ? String(repeating: #"\n"#, count: lines) + "End." : ""
            fields.append(#""message":"\#(bodies[index % bodies.count])\#(tail)""#)
            fields.append(#""click":"https://pond.example/item/\#(index)""#)
            let open = #"{"action":"view","label":"Open","url":"https://pond.example/item/\#(index)"}"#
            // One `http` action, for the test that a tap alone sends nothing
            // (#108). `.example` never resolves, so nothing goes out even if
            // that breaks. Its label tries to push the host out of the
            // confirmation (#115).
            let breaks = String(repeating: #"\n"#, count: 60)
            let restart = #",{"action":"http","label":"Restart\#(breaks)the pond","url":"https://pond.example/restart"}"#
            // And the longest confirmation there is (#122): the longest
            // method, `http`, a port, a host far past what's shown, whose end
            // is someone else's, and a long path.
            let filler = String(repeating: "w", count: 50)
            let longHost = "pond.example.\(filler).\(filler).\(filler).evil.example"
            let longURL = "http://\(longHost):65535/api/\(filler)/\(filler)?then=open-the-garage"
            let garage = #",{"action":"http","label":"Garage","url":"\#(longURL)","method":"OPTIONS"}"#
            if id == httpActionID, let link = viewActionLink {
                let label = "Open the report on the pond, its pump, the reeds and every goose seen there since spring"
                fields.append(#""actions":[{"action":"view","label":"\#(label)","url":"\#(link)"}]"#)
            } else {
                fields.append(#""actions":[\#(open)\#(id == httpActionID ? restart + garage : "")]"#)
            }
        case 3:
            // No real host: nothing in a UI-test run may reach the network.
            if id == externalAttachmentID {
                fields.append(#""message":"Report linked.""#)
                fields.append(#""attachment":{"name":"report-\#(index).pdf","url":"https://\#(externalAttachmentHost)/report-\#(index).pdf"}"#)
            } else if id == markdownAttachmentID {
                fields.append(#""message":"You received a file: report-\#(index).txt""#)
                fields.append(#""content_type":"text/markdown""#)
                fields.append(#""attachment":{"name":"report-\#(index).txt","type":"text/plain; charset=utf-8","size":113,"expires":\#(time + 86_400),"url":"https://ntfy.pond.example:8443/file/\#(id).txt"}"#)
            } else {
                // The downloaded one expired a minute after it was sent.
                let expires = id == downloadedAttachmentID ? time + 60 : time + 86_400
                fields.append(#""message":"Snapshot attached.""#)
                fields.append(#""attachment":{"name":"snapshot-\#(index).png","type":"image/png","size":48213,"expires":\#(expires),"url":"https://ntfy.pond.example:8443/file/\#(id).png"}"#)
            }
        default:
            fields.append(#""message":"\#(bodies[index % bodies.count])""#)
            // Every priority turns up somewhere, so each inbox (#41) has
            // something to show: 5 comes from case 1, and these add 4, 2 and 1.
            let priority = switch index % 12 {
            case 4: 4
            case 10: 2
            case 11: 1
            default: 3
            }
            fields.append(#""priority":\#(priority)"#)
        }

        return "{" + fields.joined(separator: ",") + "}"
    }

    private static let headlines = [
        "Nightly backup finished",
        "Disk usage above 80 percent",
        "Front door opened",
        "Build 1432 passed",
        "Certificate renews in 7 days",
        "Pond pump restarted",
        "Water level normal",
        "Temperature sensor offline",
        "New release published",
        "Garage left open",
    ]

    private static let bodies = [
        "Everything went as expected and there is nothing to do.",
        "The sensor on the north side has not reported for twenty minutes.",
        "Two volumes were skipped because they were already up to date.",
        "Someone rang the bell at the side gate and left a parcel.",
        "The job took longer than usual but finished without errors.",
    ]
}
