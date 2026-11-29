//
//  NtfyMessageTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Every field of the subscribe API decodes, and nothing a newer server adds
/// can fail a message (#3).
@Suite("ntfy message decoding")
struct NtfyMessageTests {

    @Test("A message with every field decodes each one")
    func fullMessage() throws {
        let message = try Fixture.message("ntfy-message-full")

        #expect(message.id == "sPs71M8A2T")
        #expect(message.sequenceID == "seq-backup-42")
        #expect(message.effectiveSequenceID == "seq-backup-42")
        #expect(message.time == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(message.expires == Date(timeIntervalSince1970: 1_700_043_200))
        #expect(message.event == .message)
        #expect(message.topic == "backups")
        #expect(message.title == "Nightly backup")
        #expect(message.message == "**Done** in 4m 12s")
        #expect(message.priority == 4)
        #expect(message.effectivePriority == 4)
        #expect(message.tags == ["white_check_mark", "backup"])
        #expect(message.clickURL == URL(string: "https://status.example.com/backups"))
        #expect(message.iconURL == URL(string: "https://example.com/icon.png"))
        #expect(message.contentType == "text/markdown")
        #expect(message.isMarkdown)
        #expect(message.encoding == nil, "an empty encoding means UTF-8")
        #expect(!message.isBase64Encoded)
    }

    @Test("All four action kinds decode with their own fields")
    func actions() throws {
        let actions = try Fixture.message("ntfy-message-full").actions
        try #require(actions.count == 4)

        let view = actions[0]
        #expect(view.kind == .view)
        #expect(view.id == "a1")
        #expect(view.label == "Open log")
        #expect(view.url == "https://example.com/log")
        #expect(view.clear)

        let http = actions[1]
        #expect(http.kind == .http)
        #expect(http.effectiveMethod == "PUT")
        #expect(http.headers == ["Authorization": "Bearer abc"])
        #expect(http.body == #"{"job":"backup"}"#)
        #expect(!http.clear)

        let broadcast = actions[2]
        #expect(broadcast.kind == .broadcast)
        #expect(broadcast.intent == "io.heckel.ntfy.USER_ACTION")
        #expect(broadcast.extras == ["cmd": "pic"])

        let copy = actions[3]
        #expect(copy.kind == .copy)
        #expect(copy.value == "123456")
    }

    @Test("An http action without a method defaults to POST, as the server does")
    func httpDefaultsToPost() {
        #expect(NtfyAction(kind: .http, label: "Go").effectiveMethod == "POST")
    }

    @Test("An attachment decodes name, type, size, expiry and URL")
    func attachment() throws {
        let attachment = try #require(try Fixture.message("ntfy-message-full").attachment)
        #expect(attachment.name == "backup.log")
        #expect(attachment.type == "text/plain")
        #expect(attachment.size == 20480)
        #expect(attachment.expires == Date(timeIntervalSince1970: 1_700_010_800))
        #expect(attachment.fileURL == URL(string: "https://ntfy.example.com/file/sPs71M8A2T.txt"))
    }

    @Test("An external attachment with no name is named after its URL")
    func externalAttachment() throws {
        let attachment = try #require(try Fixture.message("ntfy-message-external-attachment").attachment)
        #expect(attachment.name == "report.pdf")
        #expect(attachment.size == nil)
        #expect(attachment.expires == nil)
    }

    @Test("A minimal message fills in the defaults")
    func minimalMessage() throws {
        let message = try Fixture.message("ntfy-message-minimal")
        #expect(message.title == nil)
        #expect(message.priority == nil)
        #expect(message.effectivePriority == 3)
        #expect(message.tags.isEmpty)
        #expect(message.actions.isEmpty)
        #expect(message.attachment == nil)
        #expect(message.sequenceID == nil)
        #expect(message.effectiveSequenceID == message.id)
        #expect(!message.isMarkdown)
    }

    @Test("Base64 bodies and content types with parameters are recognised")
    func base64AndMarkdownParameters() throws {
        let message = try Fixture.message("ntfy-message-base64")
        #expect(message.isBase64Encoded)
        #expect(message.isMarkdown)
    }

    @Test(
        "Every event type decodes",
        arguments: [
            ("ntfy-event-open", NtfyEvent.open),
            ("ntfy-event-keepalive", .keepalive),
            ("ntfy-message-minimal", .message),
            ("ntfy-event-message-delete", .messageDelete),
            ("ntfy-event-message-clear", .messageClear),
            ("ntfy-event-poll-request", .pollRequest),
            ("ntfy-event-future", .unknown("message_reaction")),
        ]
    )
    func events(fixture: String, expected: NtfyEvent) throws {
        #expect(try Fixture.message(fixture).event == expected)
    }

    @Test("Only open and keepalive count as control events")
    func controlEvents() {
        #expect(NtfyEvent.open.isControl)
        #expect(NtfyEvent.keepalive.isControl)
        #expect(!NtfyEvent.message.isControl)
        #expect(!NtfyEvent.messageDelete.isControl)
        #expect(!NtfyEvent.unknown("x").isControl)
    }

    @Test("open and keepalive have no expiry, and a multi-topic open lists its topics")
    func openEvent() throws {
        let open = try Fixture.message("ntfy-event-open")
        #expect(open.expires == nil)
        #expect(open.topic == "alerts,backups")
    }

    @Test("A poll request carries the poll ID")
    func pollRequest() throws {
        #expect(try Fixture.message("ntfy-event-poll-request").pollID == "sPs71M8A2T")
    }

    @Test("Delete and clear events point at a sequence ID")
    func deleteAndClear() throws {
        #expect(try Fixture.message("ntfy-event-message-delete").sequenceID == "seq-backup-42")
        #expect(try Fixture.message("ntfy-event-message-clear").sequenceID == "seq-backup-42")
    }

    @Test("Unknown fields are ignored and broken actions are dropped, not fatal")
    func unknownFields() throws {
        let message = try Fixture.message("ntfy-message-unknown-fields")
        #expect(message.message == "hi")
        #expect(message.attachment?.name == "pic.jpg")
        // View, plus the unknown kind. The one missing `action` and the bare
        // string are dropped.
        #expect(message.actions.map(\.kind) == [.view, .unknown("teleport")])
    }

    @Test("Encoding writes the server's wire format back, and round-trips")
    func roundTrip() throws {
        let original = try Fixture.message("ntfy-message-full")
        let data = try JSONEncoder().encode(original)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["time"] as? Int == 1_700_000_000)
        #expect(object["sequence_id"] as? String == "seq-backup-42")
        #expect(object["content_type"] as? String == "text/markdown")
        #expect(try JSONDecoder().decode(NtfyMessage.self, from: data) == original)
    }

    @Test("The apple object from ntfy PR 1908 decodes, and round-trips (#15)")
    func appleOptions() throws {
        let json = #"{"id":"a","time":1700000000,"event":"message","topic":"t","priority":5,"apple":{"critical":true,"sound":"siren","volume":0.8}}"#
        let message = try JSONDecoder().decode(NtfyMessage.self, from: Data(json.utf8))
        #expect(message.apple == NtfyAppleOptions(critical: true, sound: "siren", volume: 0.8))
        let again = try JSONDecoder().decode(NtfyMessage.self, from: try JSONEncoder().encode(message))
        #expect(again == message)
    }

    @Test("A missing or malformed apple object never costs the message (#15)")
    func appleOptionsLenient() throws {
        func decode(_ apple: String) throws -> NtfyMessage {
            let json = #"{"id":"a","time":1700000000,"event":"message","topic":"t","message":"hi""# + apple + "}"
            return try JSONDecoder().decode(NtfyMessage.self, from: Data(json.utf8))
        }
        #expect(try decode("").apple == nil)
        #expect(try decode(#","apple":"yes""#).apple == nil)
        #expect(try decode(#","apple":"yes""#).message == "hi")
        // A wrong-typed field drops only that field.
        #expect(try decode(#","apple":{"critical":"maybe","volume":0.5}"#).apple == NtfyAppleOptions(volume: 0.5))
    }

    @Test("An out-of-range priority is clamped")
    func priorityClamp() {
        let low = NtfyMessage(id: "a", time: .now, topic: "t", priority: 0)
        let high = NtfyMessage(id: "b", time: .now, topic: "t", priority: 9)
        #expect(low.effectivePriority == 1)
        #expect(high.effectivePriority == 5)
    }
}
