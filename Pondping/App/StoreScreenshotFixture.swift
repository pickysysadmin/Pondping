//
//  StoreScreenshotFixture.swift
//  Pondping
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The made-up servers and messages in the App Store and website screenshots
/// (#142), seeded instead of `UITestFixture`'s corpus.
///
/// Apart from `UITestFixture` because that one exists to be awkward: repeated
/// headlines, hostile action labels, counts the tests rely on. This one only
/// has to look like somebody's real topics, so no test asserts on its words.
/// It takes the same route in (`JSONDecoder` → `NtfyMessage` → `upsert`), and
/// is guarded the same way, by a launch argument and not `#if DEBUG`.
///
/// Nothing here is real. Hosts are `example.com`, which is reserved for this
/// (and ntfy.sh, with a made-up topic), and a UI-test launch is offline anyway (`OfflineNtfyAPI`).
enum StoreScreenshotFixture {

    /// Passed with `AppEnvironment.uiTestingArgument`, instead of
    /// `UITestFixture.argument`.
    static let argument = "-PondpingUITestStoreScreenshots"

    static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument)
    }

    /// 9:41 today, the time in the simulator's status bar, so no message is
    /// newer than the clock above it. Before 9:41 it's now, because a message
    /// in the future gets its time limited as it's stored (#116).
    static func clock(now: Date = .now, calendar: Calendar = .current) -> Date {
        let shown = calendar.date(bySettingHour: 9, minute: 41, second: 0, of: now) ?? now
        return min(shown, now)
    }

    struct Topic {
        let server: String
        let topic: String
        let displayName: String
        var isMuted = false
        /// Newest first.
        let messages: [Message]
    }

    struct Message {
        let id: String
        let minutesAgo: Int
        let title: String
        let body: String
        var priority = 3
        var tags: [String] = []
        var isMarkdown = false
        var isRead = false
        var click: String?
        var actions: [NtfyAction] = []
        var attachment: NtfyAttachment?
    }

    private static let home = "https://ntfy.example.com"
    private static let hour = 60
    private static let day = 24 * 60

    /// The messages the screenshots open, mirrored in `StoreScreenshotTests`.
    /// The backup message's table comes last, because the list's preview runs a
    /// table's cells together.
    static let markdownMessageID = "shotBackup"
    static let imageMessageID = "shotCamera"

    static let topics: [Topic] = [
        Topic(server: home, topic: "backups", displayName: "Backups", messages: [
            Message(
                id: markdownMessageID, minutesAgo: 34, title: "Nightly backup finished",
                body: """
                All **4 jobs** finished in 18 minutes, and every archive passed its check. There is nothing you need to do this morning.

                > 1.4 TB free on the backup drive, about seven months at this rate.

                - Off-site copy starts at **22:00**
                - The oldest snapshot, `2026-w38`, is removed on Sunday

                ## Jobs

                | Job | Size | Time |
                |---|---|---|
                | Photos | 212 GB | 9 min |
                | Documents | 38 GB | 4 min |
                | Databases | 6 GB | 3 min |
                | Home Assistant | 1 GB | 2 min |
                """,
                tags: ["white_check_mark", "backup"], isMarkdown: true,
                actions: [
                    NtfyAction(kind: .view, label: "View Log", url: "https://backup.example.com/log"),
                    NtfyAction(kind: .view, label: "Open Dashboard", url: "https://backup.example.com"),
                ]
            ),
            Message(id: "shotB2", minutesAgo: day + 36, title: "Nightly backup finished",
                    body: "All 4 jobs finished in 17 minutes.", tags: ["white_check_mark"], isRead: true),
            Message(id: "shotB3", minutesAgo: 2 * day + 31, title: "Backup drive is 80% full",
                    body: "About seven months of room left at the current rate.", priority: 4, tags: ["floppy_disk"], isRead: true),
        ]),
        Topic(server: home, topic: "pond-camera", displayName: "Pond Camera", messages: [
            Message(
                id: imageMessageID, minutesAgo: 2 * hour + 12, title: "Movement at the pond",
                body: "One visitor by the reeds, just after sunrise. It stayed for eleven minutes.",
                tags: ["camera"],
                attachment: NtfyAttachment(
                    name: "pond-sunrise.png", type: "image/png", size: 0,
                    url: "https://ntfy.example.com/file/shotCamera.png"
                )
            ),
            Message(id: "shotC2", minutesAgo: 15 * hour, title: "Movement at the pond",
                    body: "Two visitors on the north bank.", tags: ["camera"]),
            Message(id: "shotC3", minutesAgo: day + 14 * hour, title: "Camera battery at 30%",
                    body: "Expect about nine more days.", tags: ["battery"], isRead: true),
        ]),
        Topic(server: home, topic: "home", displayName: "Home", messages: [
            Message(id: "shotH1", minutesAgo: 6, title: "Washing machine is done",
                    body: "The cotton cycle finished at 9:35.", tags: ["basket"]),
            Message(id: "shotH2", minutesAgo: 51, title: "Garage door left open",
                    body: "It has been open for 20 minutes and nobody is home.", priority: 4, tags: ["warning"]),
            Message(id: "shotH3", minutesAgo: 13 * hour, title: "Parcel at the side gate",
                    body: "The doorbell rang at 20:41. A parcel was left by the gate.", tags: ["package"]),
            Message(id: "shotH4", minutesAgo: day + 3 * hour, title: "Frost expected tonight",
                    body: "Down to −3 °C by 5:00. The garden tap is still on.", tags: ["snowflake"], isRead: true),
        ]),
        Topic(server: home, topic: "servers", displayName: "Servers", messages: [
            Message(id: "shotS1", minutesAgo: 88, title: "Disk almost full on nas-01",
                    body: "/var is at 94%. The largest folder is /var/log, at 31 GB.", priority: 5, tags: ["rotating_light"]),
            Message(id: "shotS2", minutesAgo: 4 * hour, title: "Certificate renewed",
                    body: "*.example.com is valid for another 90 days.", tags: ["lock"]),
            Message(id: "shotS3", minutesAgo: 17 * hour, title: "3 updates ready to install",
                    body: "web-01 needs a restart afterwards.", priority: 2, tags: ["package"]),
            Message(id: "shotS4", minutesAgo: 2 * day + 5 * hour, title: "web-01 is back up",
                    body: "It was down for 2 minutes.", tags: ["green_circle"], isRead: true),
        ]),
        Topic(server: home, topic: "builds", displayName: "Builds", isMuted: true, messages: [
            Message(id: "shotD1", minutesAgo: 3 * hour, title: "Build 1432 passed",
                    body: "main, 214 tests in 3 min 8 s.", tags: ["hammer"]),
            Message(id: "shotD2", minutesAgo: 19 * hour, title: "Build 1431 failed",
                    body: "2 of 214 tests failed on main.", tags: ["x"]),
        ]),
        Topic(server: "https://ntfy.sh", topic: "book-club-2k9f", displayName: "Book Club", messages: [
            Message(id: "shotN1", minutesAgo: 14 * hour + 20, title: "Thursday, 19:00 at the library",
                    body: "We're reading up to chapter twelve. Bring a snack to share.", tags: ["books"]),
        ]),
    ]

    // MARK: - Seeding

    static func seed(into store: SwiftDataStore, files: AttachmentFiles?, now: Date = clock()) async {
        do {
            let picture = pondPicture()
            for topic in topics {
                let url = try NtfyServerURL(topic.server)
                let server = try await store.addServer(url, authKind: url.isNtfySH ? .none : .basic, usesRelay: !url.isNtfySH)
                let subscription = try await store.addSubscription(topic: topic.topic, serverID: server.id)
                try await store.rename(subscriptionID: subscription.id, to: topic.displayName)
                if topic.isMuted { try await store.setMuted(true, subscriptionID: subscription.id) }

                // Oldest first, as a poll returns them.
                let messages = try topic.messages.reversed().map {
                    try decoded($0, topic: topic.topic, now: now, pictureSize: picture?.count ?? 0)
                }
                try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
                let read = topic.messages.filter(\.isRead).map { MessageID(subscriptionID: subscription.id, ntfyID: $0.id) }
                try await store.setRead(read, true)

                let pictureID = MessageID(subscriptionID: subscription.id, ntfyID: imageMessageID)
                if let picture, let files, let attachment = try await store.message(id: pictureID)?.attachment {
                    let temporary = URL.temporaryDirectory.appending(path: "fixture-\(UUID().uuidString).png")
                    try picture.write(to: temporary)
                    let path = AttachmentFiles.relativePath(for: pictureID, name: attachment.name.text, type: attachment.type)
                    try files.install(temporary, at: path)
                    try await store.setAttachmentLocalPath(path, id: pictureID, attachmentURL: attachment.url)
                }
            }
        } catch {
            // log-rule: screenshot launches only; a seed error from the in-memory fixture, no reader data.
            print("[Pondping] Store screenshot fixture failed to seed: \(error)")
        }
    }

    /// Through the wire format and back, so the shots show what the app would
    /// make of a real response.
    private static func decoded(_ message: Message, topic: String, now: Date, pictureSize: Int) throws -> NtfyMessage {
        var attachment = message.attachment
        attachment?.size = Int64(pictureSize)
        let wire = NtfyMessage(
            id: message.id,
            time: now.addingTimeInterval(TimeInterval(-message.minutesAgo * 60)),
            topic: topic,
            title: message.title,
            message: message.body,
            priority: message.priority,
            tags: message.tags,
            click: message.click,
            actions: message.actions,
            attachment: attachment,
            contentType: message.isMarkdown ? "text/markdown" : nil
        )
        return try JSONDecoder().decode(NtfyMessage.self, from: JSONEncoder().encode(wire))
    }

    // MARK: - The camera's picture

    /// A goose on a pond at sunrise. Drawn, like `UITestFixture`'s, so there's
    /// no image to license and nothing added to the app's resources.
    private static func pondPicture() -> Data? {
        let width = 1600.0, height = 1000.0, waterline = 430.0
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        func color(_ hex: UInt32, _ alpha: Double = 1) -> CGColor {
            CGColor(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                    blue: Double(hex & 0xFF) / 255, alpha: alpha)
        }
        func gradient(_ colors: [CGColor], from start: Double, to end: Double, in rect: CGRect) {
            guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) else { return }
            context.saveGState()
            context.clip(to: rect)
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: start), end: CGPoint(x: 0, y: end),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.restoreGState()
        }
        func fill(_ fillColor: CGColor, _ build: (CGMutablePath) -> Void) {
            let path = CGMutablePath()
            build(path)
            context.addPath(path)
            context.setFillColor(fillColor)
            context.fillPath()
        }
        func ellipse(_ fillColor: CGColor, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            context.setFillColor(fillColor)
            context.fillEllipse(in: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
        }

        // Sky, sun and two rows of hills.
        gradient([color(0xFFD9A0), color(0xF7A889), color(0x7F8FC0)], from: waterline, to: height,
                 in: CGRect(x: 0, y: waterline, width: width, height: height - waterline))
        for (size, alpha) in [(420.0, 0.12), (300.0, 0.18), (170.0, 1.0)] {
            ellipse(color(0xFFF1CF, alpha), 1130, 590, size, size)
        }
        func hills(_ hillColor: CGColor, base: Double, swing: Double, period: Double, phase: Double) {
            fill(hillColor) { path in
                path.move(to: CGPoint(x: 0, y: waterline))
                for x in stride(from: 0.0, through: width, by: 8) {
                    let y = base + swing * sin(x / period + phase) + swing * 0.4 * sin(x / (period * 0.37) + phase * 2)
                    path.addLine(to: CGPoint(x: x, y: waterline + y))
                }
                path.addLine(to: CGPoint(x: width, y: waterline))
                path.closeSubpath()
            }
        }
        hills(color(0x8A86AE), base: 120, swing: 42, period: 230, phase: 0.6)
        hills(color(0x4F6A78), base: 58, swing: 26, period: 150, phase: 2.1)

        // Water, with the sun's track on it.
        gradient([color(0x24485A), color(0xD99C86)], from: 0, to: waterline,
                 in: CGRect(x: 0, y: 0, width: width, height: waterline))
        for step in 0..<15 {
            let y = waterline - 14 - Double(step) * 27
            let spread = 130 + Double(step) * 13
            let shift = 26 * sin(Double(step) * 2.3)
            ellipse(color(0xFFEBC4, 0.62 - Double(step) * 0.034), 1130 + shift, y, spread, 8)
        }

        // The goose, its reflection first.
        func goose(_ x: Double, _ y: Double, flipped: Bool, alpha: Double) {
            context.saveGState()
            context.translateBy(x: x, y: y)
            if flipped { context.scaleBy(x: 1, y: -0.8) }
            context.setAlpha(alpha)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            // Body and tail.
            fill(color(0x6B5847)) { path in
                path.move(to: CGPoint(x: -190, y: 74))
                path.addCurve(to: CGPoint(x: 130, y: 50), control1: CGPoint(x: -110, y: 118), control2: CGPoint(x: 60, y: 140))
                path.addCurve(to: CGPoint(x: 80, y: 0), control1: CGPoint(x: 150, y: 24), control2: CGPoint(x: 120, y: 0))
                path.addLine(to: CGPoint(x: -110, y: 0))
                path.addCurve(to: CGPoint(x: -190, y: 74), control1: CGPoint(x: -150, y: 4), control2: CGPoint(x: -176, y: 40))
            }
            // Breast, then the folded wing.
            ellipse(color(0xD8C8B4), 86, 38, 96, 74)
            fill(color(0x4C3E33)) { path in
                path.move(to: CGPoint(x: -172, y: 70))
                path.addCurve(to: CGPoint(x: 56, y: 66), control1: CGPoint(x: -90, y: 106), control2: CGPoint(x: 20, y: 112))
                path.addCurve(to: CGPoint(x: -172, y: 70), control1: CGPoint(x: 20, y: 22), control2: CGPoint(x: -90, y: 28))
            }
            // Neck, head, cheek, bill and eye.
            context.setStrokeColor(color(0x1D1B1C))
            context.setLineWidth(36)
            context.setLineCap(.round)
            context.move(to: CGPoint(x: 102, y: 66))
            context.addCurve(to: CGPoint(x: 128, y: 206), control1: CGPoint(x: 150, y: 110), control2: CGPoint(x: 96, y: 160))
            context.strokePath()
            ellipse(color(0x1D1B1C), 138, 212, 66, 50)
            ellipse(color(0xF3EEE6), 130, 200, 26, 34)
            fill(color(0x1D1B1C)) { path in
                path.move(to: CGPoint(x: 160, y: 226))
                path.addLine(to: CGPoint(x: 206, y: 204))
                path.addLine(to: CGPoint(x: 160, y: 196))
                path.closeSubpath()
            }
            ellipse(color(0xF3EEE6), 150, 219, 7, 7)
            context.endTransparencyLayer()
            context.restoreGState()
        }
        goose(620, 250, flipped: true, alpha: 0.28)
        for (w, alpha) in [(470.0, 0.30), (640.0, 0.18)] {
            context.setStrokeColor(color(0xFFEBD6, alpha))
            context.setLineWidth(5)
            context.strokeEllipse(in: CGRect(x: 600 - w / 2, y: 250 - w * 0.045, width: w, height: w * 0.09))
        }
        goose(620, 248, flipped: false, alpha: 1)

        // Reeds in front, on both sides.
        for index in 0..<26 {
            let left = index < 15
            let x = left ? 14 + Double(index) * 23 : 1330 + Double(index - 15) * 26
            let tall = 270 + 130 * abs(sin(Double(index) * 1.9))
            let lean = 34 * sin(Double(index) * 2.7)
            context.setStrokeColor(color(index.isMultiple(of: 2) ? 0x1E3329 : 0x2B4636))
            context.setLineWidth(8)
            context.setLineCap(.round)
            context.move(to: CGPoint(x: x, y: -10))
            context.addQuadCurve(to: CGPoint(x: x + lean, y: tall), control: CGPoint(x: x, y: tall * 0.6))
            context.strokePath()
            if index.isMultiple(of: 3) {
                context.setStrokeColor(color(0x4A2F20))
                context.setLineWidth(21)
                context.move(to: CGPoint(x: x + lean, y: tall - 26))
                context.addLine(to: CGPoint(x: x + lean * 1.1, y: tall + 40))
                context.strokePath()
            }
        }

        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
