//
//  MessageTextTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Tags, rows, plain-text links, action requests and date groups (#7).
@Suite("Message text")
struct MessageTextTests {

    private func snapshot(
        title: String? = "Title",
        body: String = "Body",
        isMarkdown: Bool = false,
        tags: [String] = [],
        time: Date = TestDate.reference
    ) -> MessageSnapshot {
        MessageSnapshot(
            id: MessageID(subscriptionID: UUID(), ntfyID: "m1"),
            sequenceID: "m1", time: time, title: title, body: body,
            isMarkdown: isMarkdown, priority: 3, tags: tags, click: nil, icon: nil,
            actions: [], isRead: false, readAt: nil, attachment: nil
        )
    }

    // MARK: Tags

    @Test("The bundled emoji table loads and maps ntfy's common tags")
    func bundledTable() {
        #expect(EmojiTags.table.count > 1_500)
        #expect(EmojiTags.table["warning"] == "⚠️")
        #expect(EmojiTags.table["rotating_light"] == "🚨")
        #expect(EmojiTags.table["+1"] == "👍")
    }

    @Test("Shortcodes become emoji in order, and other tags stay words")
    func splitTags() {
        let split = EmojiTags.split(["warning", "backup", "Tada", "", "db-01"])
        #expect(split.emoji == "⚠️🎉")
        #expect(split.words == ["backup", "db-01"])
    }

    // MARK: Rows

    @Test("A row puts the emoji before the title and previews the body on one line")
    func rowWithTitle() {
        let row = MessageRow(snapshot(title: "Disk full", body: "Volume /data\n\nis at 98%", tags: ["warning", "nas"]))
        #expect(row.headline == "⚠️ Disk full")
        #expect(row.preview == "Volume /data is at 98%")
        #expect(row.tagWords == ["nas"])
    }

    @Test("Without a title the body is the headline, with no preview")
    func rowWithoutTitle() {
        let row = MessageRow(snapshot(title: nil, body: "Just a body"))
        #expect(row.headline == "Just a body")
        #expect(row.preview == nil)
        #expect(MessageRow(snapshot(title: "  ", body: "")).headline == "Untitled")
    }

    @Test("A markdown body is previewed without its markup")
    func markdownPreview() {
        let row = MessageRow(snapshot(body: "## Summary\n\nAll **5** jobs. See the [log](https://x.example).", isMarkdown: true))
        #expect(row.preview == "Summary All 5 jobs. See the log.")
    }

    @Test("A plain body keeps its asterisks and hashes")
    func plainPreviewIsLiteral() {
        let row = MessageRow(snapshot(body: "# not a heading *literally*"))
        #expect(row.preview == "# not a heading *literally*")
    }

    // MARK: Plain text

    @Test("URLs in a plain body become links, and nothing else does")
    func linkified() throws {
        let text = PlainText.linkified("Build failed, see https://ci.example/1432 for *details*.")
        let linked = text.runs.filter { $0.link != nil }
        #expect(linked.count == 1)
        let run = try #require(linked.first)
        #expect(String(text[run.range].characters) == "https://ci.example/1432")
        #expect(String(text.characters).contains("*details*"))
    }

    /// The Mac's "Open …" accessibility actions come from these (#22).
    @Test("A body's links are listed in order with their words, a styled link once")
    func links() throws {
        let markdown = try AttributedString(markdown: "See [the **full** log](https://ci.example/log) or https://ci.example/1432.")
        let links = PlainText.links(in: markdown)
        // Foundation's markdown parser links the bare URL too.
        #expect(links.map(\.title) == ["the full log", "https://ci.example/1432"])
        #expect(links.map(\.url.absoluteString) == ["https://ci.example/log", "https://ci.example/1432"])

        let plain = PlainText.links(in: PlainText.linkified("a https://a.example b https://b.example"))
        #expect(plain.map(\.title) == ["https://a.example", "https://b.example"])
        #expect(PlainText.links(in: AttributedString("no links here")).isEmpty)
    }

    // MARK: Actions

    // THREAT-MODEL I19
    @Test("An http action posts by default, with the publisher's headers and body and nothing else")
    func httpRequestDefaults() throws {
        let action = NtfyAction(kind: .http, label: "Restart", url: "https://hooks.example/restart",
                                headers: ["X-Token": "abc"], body: "{\"now\":true}")
        let request = try #require(action.httpRequest())
        #expect(request.httpMethod == "POST")
        #expect(request.url == URL(string: "https://hooks.example/restart"))
        #expect(request.value(forHTTPHeaderField: "X-Token") == "abc")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == Data("{\"now\":true}".utf8))
    }

    // THREAT-MODEL I19
    @Test("An http action's method is honoured, and only web URLs are sent")
    func httpRequestMethodAndScheme() {
        let get = NtfyAction(kind: .http, label: "Ping", url: "http://lan.local/ping", method: "get")
        #expect(get.httpRequest()?.httpMethod == "GET")
        #expect(get.httpRequest()?.httpBody == nil)
        #expect(NtfyAction(kind: .http, label: "x", url: "file:///etc/passwd").httpRequest() == nil)
        #expect(NtfyAction(kind: .http, label: "x", url: nil).httpRequest() == nil)
        #expect(NtfyAction(kind: .view, label: "x", url: "https://a.example").httpRequest() == nil)
    }

    @Test("Broadcast and unknown actions get no button")
    func shownActions() {
        #expect(NtfyAction(kind: .view, label: "Open", url: "https://a.example").isShown)
        #expect(NtfyAction(kind: .copy, label: "Copy", value: "x").isShown)
        #expect(NtfyAction(kind: .http, label: "Go", url: "https://a.example").isShown)
        #expect(!NtfyAction(kind: .http, label: "Go", url: "ftp://a.example").isShown)
        #expect(!NtfyAction(kind: .broadcast, label: "Tasker").isShown)
        #expect(!NtfyAction(kind: .unknown("future"), label: "?").isShown)
    }

    // THREAT-MODEL I19
    @Test("F-4a2b291ca2, F-a90e260fd4: a method that isn't one of HTTP's gets no button and no request (#95)", arguments: [
        "GET request to safe.example. Sends a", "SAFE.EXAMPLE", "GET\n", "PO ST", "BREW", "TRACE", "CONNECT",
    ])
    func f_4a2b291ca2_unknownMethodsAreRefused(method: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://evil.example/x", method: method)
        if method.trimmingCharacters(in: .whitespacesAndNewlines) == "GET" {
            #expect(action.httpRequest()?.httpMethod == "GET")
        } else {
            #expect(action.httpRequest() == nil)
            #expect(!action.isShown)
        }
    }

    // THREAT-MODEL I19
    @Test("Every method ntfy's clients send still works (#95)", arguments: ["GET", "HEAD", "post", "Put", "PATCH", "delete", "OPTIONS"])
    func knownMethodsAreSent(method: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", method: method)
        #expect(action.httpRequest()?.httpMethod == method.uppercased())
        #expect(action.isShown)
    }

    // THREAT-MODEL I19
    @Test("F-60ee4def90: a publisher's Host header is dropped, so the request goes where the confirmation says (#95)",
          arguments: ["Host", "host", " HOST "])
    func f_60ee4def90_hostHeaderIsDropped(field: String) throws {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x",
                                headers: [field: "other.example", "X-Token": "abc"])
        let request = try #require(action.httpRequest())
        #expect(request.allHTTPHeaderFields == ["X-Token": "abc"])
    }

    // THREAT-MODEL I19
    @Test("The confirmation names the method and host before anything is sent")
    func confirmationText() {
        let action = NtfyAction(kind: .http, label: "Open garage", url: "https://home.example/garage", method: "PUT")
        #expect(MessageDetailView.confirmation(for: action) == "Sends a PUT request to home.example.")
    }

    @Test("Copy takes the title and the body")
    func copyText() {
        #expect(MessageDetailView.copyText(for: snapshot(title: "T", body: "B")) == "T\n\nB")
        #expect(MessageDetailView.copyText(for: snapshot(title: nil, body: "B")) == "B")
    }

    // MARK: Groups

    @Test("Rows group by day with TODAY, YESTERDAY and a long date")
    func grouping() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        let now = TestDate.reference
        let rows = [0.0, 0.01, 1, 3].map { MessageRow(snapshot(time: now.addingTimeInterval(-$0 * 86_400))) }
        let groups = MessageGrouping.groups(for: rows, now: now, calendar: calendar)
        #expect(groups.map(\.rows.count) == [2, 1, 1])
        #expect(groups[0].title == "TODAY")
        #expect(groups[1].title == "YESTERDAY")
        #expect(groups[2].title == groups[2].title.uppercased())
        #expect(groups[2].title.contains("2027"))
    }

    @Test("F-8d2fa7f753: an http action's response is bounded in time and size (#48)")
    func f_8d2fa7f753_actionBounds() {
        let configuration = MessageDetailView.actionSession.configuration
        #expect(configuration.timeoutIntervalForResource == MessageDetailView.actionTimeout)
        #expect(MessageDetailView.actionTimeout <= 60)
        #expect(MessageDetailView.actionBodyLimit <= 64 << 10)
    }

    // THREAT-MODEL I19
    @Test("F-6c76d1bf6d: the action session keeps no cookies or cache, so a host can't link one action to the next (#73)")
    func f_6c76d1bf6d_actionSessionKeepsNoCookies() {
        let configuration = MessageDetailView.actionSession.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil)
    }

    // THREAT-MODEL I19
    @Test("X-604617b4d7: the action session keeps no credentials, so one action's sign-in isn't used by a later one (#97)")
    func x_604617b4d7_actionSessionKeepsNoCredentials() {
        #expect(MessageDetailView.actionSession.configuration.urlCredentialStorage == nil)
    }

    // THREAT-MODEL I19
    @Test("F-c4924de193: the action's redirect rule keeps a confirmed request on the host it showed")
    func f_c4924de193_actionRedirectStaysOnHost() {
        let confirmed = URL(string: "https://hooks.example/run")!
        func follows(_ target: String) -> Bool {
            MessageDetailView.followsActionRedirect(URLRequest(url: URL(string: target)!), confirmed: confirmed)
        }
        #expect(follows("https://hooks.example/run/2"))
        #expect(follows("https://HOOKS.example./other"))
        #expect(!follows("http://hooks.example/run"))
        #expect(!follows("https://hooks.example:8443/run"))
        #expect(!follows("http://192.168.1.1/apply.cgi"))
        #expect(!follows("https://evil.example/run"))
    }

    @Test("F-c4924de193: a redirect that wasn't followed says where the server pointed")
    func f_c4924de193_refusedRedirectStatus() throws {
        let url = URL(string: "https://hooks.example/run")!
        let redirect = try #require(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: ["Location": "http://192.168.1.1/apply.cgi"]))
        #expect(MessageDetailView.actionStatus(label: "Open door", response: redirect)
                == "Open door: the server redirected to http://192.168.1.1, which Pondping didn't follow.")
        let ok = try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil))
        #expect(MessageDetailView.actionStatus(label: "Open door", response: ok) == "Open door: done.")
    }
}
