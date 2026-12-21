//
//  ReorderedTextTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Characters that reorder the text around them, in names somebody else
/// chose (#93).
@MainActor
@Suite("Reordered text")
struct ReorderedTextTests {

    /// U+202A–202E and U+2066–2069.
    nonisolated static let controls: [Unicode.Scalar] = (Array(0x202A...0x202E) + Array(0x2066...0x2069)).compactMap(Unicode.Scalar.init)

    @Test("Every embedding, override and isolate is removed", arguments: controls)
    func removed(control: Unicode.Scalar) {
        #expect("a\(control)b".removingBidiControls == "ab")
        #expect(NtfyAccount.boundedName("Ala\(control)rms") == "Alarms")
        #expect(NtfyAccount.boundedName("\(control) \(control)") == nil, "nothing left is no name")
    }

    @Test(
        "Right-to-left text, its plain marks and joined emoji are kept",
        arguments: ["התראות", "تنبيهات 24", "abc\u{200E}", "אב\u{200F}!", "عدد\u{061C}1", "👨‍👩‍👧 Family"]
    )
    func kept(text: String) {
        #expect(text.removingBidiControls == text)
        #expect(NtfyAccount.boundedName(text) == text)
    }

    // THREAT-MODEL G5
    @Test("A link's display name can't carry an override")
    func linkName() throws {
        let link = try NtfyLink(parsing: "ntfy://example.com/mytopic?display=Al%E2%80%AEsmra")
        #expect(link.displayName == "Alsmra")
    }

    // THREAT-MODEL G5
    /// Without this, `invoice<override>fdp.html` reads as `invoicelmth.pdf`.
    @Test("A stored attachment's name shows its real extension, in the app and in a notification")
    func attachmentName() async throws {
        let store = try makeTestStore()
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let subscription = try await store.addSubscription(topic: "backups", serverID: server.id)
        let file = NtfyAttachment(name: "invoice\u{202E}fdp.html", url: "https://ntfy.example.com/file/a.html")
        let unnamed = NtfyAttachment(name: "\u{202E}", url: "https://ntfy.example.com/file/b.html")
        try await store.upsert(
            [
                NtfyMessage(id: "m1", time: .now, topic: "backups", attachment: file),
                NtfyMessage(id: "m2", time: .now, topic: "backups", attachment: unnamed),
            ],
            subscriptionID: subscription.id,
            advancesSyncMarker: true
        )

        let message = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "m1")))
        #expect(message.attachment?.name == "invoicefdp.html")
        #expect(PushNotificationContent.plainBody(message).hasSuffix("invoicefdp.html"))
        let other = try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "m2"))
        #expect(other?.attachment?.name == "attachment")
    }

    // THREAT-MODEL G5
    /// The status line puts the label and a host in one string, so a label
    /// with an override could garble the host.
    @Test("An action's label is cleaned, decoded or built, and its other values aren't touched")
    func actionLabel() throws {
        let json = Data(#"{"action":"copy","label":"Op\u202een","value":"a\u202eb"}"#.utf8)
        let action = try JSONDecoder().decode(NtfyAction.self, from: json)
        #expect(action.label == "Open")
        #expect(action.value == "a\u{202E}b", "what's copied is what was sent")
        #expect(NtfyAction(kind: .http, label: "\u{2067}Restart\u{2069}").label == "Restart")
    }
}
