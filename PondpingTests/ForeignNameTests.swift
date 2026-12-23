//
//  ForeignNameTests.swift
//  PondpingTests
//

import Foundation
import SwiftData
import Testing
@testable import Pondping

private extension SwiftDataStore {
    /// Puts names in a row as an older version stored them, uncleaned.
    func setRawNames(attachment: String, actions: Data, topic: String) throws {
        let message = try #require(try modelContext.fetch(FetchDescriptor<Message>()).first)
        message.attachmentName = attachment
        message.actionsJSON = actions
        let subscription = try #require(try modelContext.fetch(FetchDescriptor<Subscription>()).first)
        subscription.customDisplayName = topic
        try modelContext.save()
    }
}

/// Short names somebody else chose have one type, which can't hold a raw one
/// (#115). `ReorderedTextTests` has the characters that reorder text.
@MainActor
@Suite("Names other people choose")
struct ForeignNameTests {

    // THREAT-MODEL G5
    @Test("A label is one bounded line, decoded or built", arguments: [
        "Restart" + String(repeating: "\n", count: 60) + "now",
        "Restart\u{2028}\u{2029}\u{0}\u{7}\u{85}\r\nnow",
        String(repeating: "Restart ", count: 2_000),
        "R" + String(repeating: "\u{301}", count: 10_000),
    ])
    func label(raw: String) throws {
        let json = try JSONEncoder().encode(["action": "http", "label": raw, "url": "https://pond.example/x"])
        let decoded = try JSONDecoder().decode(NtfyAction.self, from: json).label
        for label in [decoded, NtfyAction(kind: .http, label: raw).label] {
            #expect(label.text.unicodeScalars.first == "R")
            #expect(label.text.count <= 128)
            #expect(label.text.unicodeScalars.count <= 1024)
            #expect(!label.text.unicodeScalars.contains { $0.properties.generalCategory == .control })
            #expect(!label.text.contains { $0.isNewline })
        }
    }

    @Test("A button whose label has nothing to show says what it does", arguments: [
        (NtfyAction.Kind.view, "Open Link"), (.http, "Send Request"), (.copy, "Copy"),
    ])
    func emptyLabel(kind: NtfyAction.Kind, shown: String) {
        for raw in ["", " \n ", "\u{202E}", "\u{200B}\u{200E}", String(repeating: "\u{200E}", count: 200) + "x"] {
            #expect(NtfyAction(kind: kind, label: raw).label.text == shown)
        }
    }

    @Test("What an action copies or sends isn't a name, and isn't touched")
    func actionData() {
        let raw = "a\n\u{202E}b"
        let action = NtfyAction(kind: .http, label: "x", headers: ["X-A": raw], body: raw, value: raw)
        #expect(action.body == raw)
        #expect(action.headers["X-A"] == raw)
        #expect(action.value == raw)
    }

    // THREAT-MODEL G5
    @Test("A row stored with raw names shows clean ones")
    func storedRaw() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        let file = NtfyAttachment(name: "a.txt", url: "https://ntfy.example.com/file/a.txt")
        try await store.upsert([Sample.message("m1", attachment: file)], subscriptionID: subscription.id, advancesSyncMarker: true)
        try await store.setRawNames(
            attachment: "in\nvoice\u{202E}.html",
            actions: Data(#"[{"action":"view","label":"Op\n\u202een","url":"https://pond.example"}]"#.utf8),
            topic: "Al\nerts\u{202E}" + String(repeating: "!", count: 500)
        )

        let message = try #require(try await store.message(id: MessageID(subscriptionID: subscription.id, ntfyID: "m1")))
        #expect(message.attachment?.name.text == "in voice.html")
        #expect(message.actions.map(\.label.text) == ["Op en"])
        let shown = try #require(try await store.subscription(id: subscription.id)).displayName
        #expect(shown.hasPrefix("Al erts!") && shown.count == 128)
    }

    @Test("A long file name keeps its extension")
    func fileName() {
        let name = String(repeating: "a", count: 200) + ".pdf"
        #expect(NtfyAttachment(name: name, url: "https://pond.example/x").name.text == name)
    }

    // THREAT-MODEL G5
    /// Decoded, or with only some of it escaped, the first host reads as the
    /// one the request goes to.
    @Test("The confirmation and a refused redirect show a host with its escapes")
    func hosts() throws {
        let url = "https://nas.local%0A%0A.evil.example/x"
        let action = NtfyAction(kind: .http, label: "Go", url: url)
        #expect(MessageDetailView.confirmation(for: action) == "Sends a POST request to nas.local%0A%0A.evil.example.")
        let international = NtfyAction(kind: .http, label: "Go", url: "https://bücher.example/x")
        #expect(MessageDetailView.confirmation(for: international) == "Sends a POST request to xn--bcher-kva.example.")

        let sent = try #require(URL(string: "https://pond.example/x"))
        let redirect = try #require(HTTPURLResponse(
            url: sent, statusCode: 302, httpVersion: nil,
            headerFields: ["Location": "https://bücher.example/"]
        ))
        #expect(MessageDetailView.actionStatus(label: "Go", response: redirect)
                == "Go: the server redirected to xn--bcher-kva.example, which Pondping didn't follow.")
        #expect(URL(string: "mailto:a@b.example")?.shownHost == nil)
    }
}
