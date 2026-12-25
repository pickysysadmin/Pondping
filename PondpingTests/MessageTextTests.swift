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
        let request = try #require(HTTPActionRequest(action)).urlRequest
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
        #expect(HTTPActionRequest(get)?.method == "GET")
        #expect(HTTPActionRequest(get)?.urlRequest.httpBody == nil)
        #expect(HTTPActionRequest(NtfyAction(kind: .http, label: "x", url: "file:///etc/passwd")) == nil)
        #expect(HTTPActionRequest(NtfyAction(kind: .http, label: "x", url: nil)) == nil)
        #expect(HTTPActionRequest(NtfyAction(kind: .view, label: "x", url: "https://a.example")) == nil)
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
            #expect(HTTPActionRequest(action)?.method == "GET")
        } else {
            #expect(HTTPActionRequest(action) == nil)
            #expect(!action.isShown)
        }
    }

    // THREAT-MODEL I19
    @Test("Every method ntfy's clients send still works (#95)", arguments: ["GET", "HEAD", "post", "Put", "PATCH", "delete", "OPTIONS"])
    func knownMethodsAreSent(method: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", method: method)
        #expect(HTTPActionRequest(action)?.method == method.uppercased())
        #expect(action.isShown)
    }

    // THREAT-MODEL I19
    @Test("F-60ee4def90: a publisher's Host header refuses the action, so no request goes anywhere else (#95, #122)",
          arguments: ["Host", "host", "HOST", "Content-Length", "transfer-encoding", "Connection"])
    func f_60ee4def90_hostHeaderIsRefused(field: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x",
                                headers: [field: "other.example", "X-Token": "abc"])
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    // THREAT-MODEL I19
    @Test("A known method override header refuses the action, however a server might spell it (#129)", arguments: [
        "X-HTTP-Method-Override", "X-HTTP-Method", "X-Method-Override",
        "x-http-method-override", "x-http-method", "X-METHOD-OVERRIDE",
        "X_HTTP_Method_Override", "X_HTTP_Method", "x_method_override", "X-HTTP_Method-Override",
        "X.HTTP.Method.Override", "X~Method~Override",
        " X-HTTP-Method-Override", "X-HTTP-Method-Override ", "X-HTTP-Method\t", "X-HTTP-Method-Override:",
        "X-HTTP-Method-Override\r\n", "X-HTTP-Method\u{0}", "\u{FEFF}X-Method-Override", "X-Method-Overr\u{131}de",
        "\u{FF38}-HTTP-Method",
    ])
    func methodOverrideHeadersAreRefused(name: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", method: "POST",
                                headers: [name: "DELETE", "X-Ok": "2"])
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    // THREAT-MODEL I19
    @Test("F-0aa33a7b43: a header that replaces the confirmed path or host refuses the action (#138)", arguments: [
        "X-Original-URL", "X-Rewrite-URL", "X-Forwarded-Host",
        "x-original-url", "X_Rewrite_URL", "X.Forwarded.Host",
    ])
    func f_0aa33a7b43_pathOverrideHeadersAreRefused(name: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x",
                                headers: [name: "/admin/delete", "X-Ok": "2"])
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    /// Over HTTP/2 CFNetwork leaves these two out and still sends the request,
    /// so what was sent wasn't what the reader confirmed.
    // THREAT-MODEL I19
    @Test("A header HTTP/2 would leave out refuses the action (#133)", arguments: [
        "Keep-Alive", "Proxy-Connection", "keep-alive", "PROXY-CONNECTION", "Keep_Alive", "Proxy.Connection",
    ])
    func headersHTTP2LeavesOutAreRefused(name: String) {
        #expect(HTTPActionRequest(NtfyAction(
            kind: .http, label: "Go", url: "https://ntfy.example.com/", headers: [name: "1", "X-Token": "abc"]
        )) == nil)
    }

    /// `Upgrade` and `TE` also describe one connection, but they go as
    /// written over either protocol, or the request fails and says so (#133).
    // THREAT-MODEL I19
    @Test("Upgrade and TE are sent (#133)", arguments: [["Upgrade": "h2c"], ["TE": "trailers"], ["TE": "gzip"]])
    func upgradeAndTEAreSent(headers: [String: String]) throws {
        let request = try #require(HTTPActionRequest(NtfyAction(
            kind: .http, label: "Go", url: "https://ntfy.example.com/", headers: headers)))
        #expect(request.urlRequest.allHTTPHeaderFields == headers)
    }

    // THREAT-MODEL I19
    @Test("A header that only resembles a method override is sent (#129)", arguments: [
        "X-HTTP-Method-Overrides", "XHTTPMethodOverride", "X-Method", "Method-Override", "X-HTTP-Method-Override-2",
    ])
    func otherHeadersNearTheOverrideNamesAreSent(name: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: [name: "DELETE"])
        #expect(HTTPActionRequest(action)?.headers == [name: "DELETE"])
    }

    // THREAT-MODEL I19
    @Test("X-6836ee2aec: a header name that isn't a token refuses the whole action (#122)", arguments: [
        "X: y\r\nHost: other.example\r\nX-Z", "X: y\r\n\r\nGET /two HTTP/1.1\r\nHost", "X\nHost", "X\rY", "X\u{0}",
        "Host: other.example, X", "X-A:", "Host ", " Host", "\tHost", "X A", "", "Ĥost", "Ｈost", "X-١", "X-é",
        "Host\u{A0}", "X\u{7F}", "X(1)", "\"X\"", "X/Y", "X@Y", "{X}",
    ])
    func x_6836ee2aec_badHeaderNames(name: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: [name: "1", "X-Ok": "2"])
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    // THREAT-MODEL I19
    @Test("X-6836ee2aec: a control byte but a tab in a header value refuses the whole action (#122, #130)", arguments: [
        "1\r\nHost: other", "1\r\n two", "1\nHost: other", "1\rHost: other", "1\u{0}two", "1\r\n", "\n",
        "✅\r\nHost: other", "é\n\u{301}two", "1\u{1}two", "1\u{B}two", "1\u{C}", "\u{1B}", "1\u{1F}", "1\u{7F}two",
    ])
    func x_6836ee2aec_badHeaderValues(value: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: ["X-A": value])
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
    }

    // THREAT-MODEL I19
    @Test("X-6836ee2aec: two header names that differ only in case refuse the action (#122)")
    func x_6836ee2aec_duplicateNames() {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: ["X-A": "1", "x-a": "2"])
        #expect(HTTPActionRequest(action) == nil)
    }

    // THREAT-MODEL I19
    @Test("Ordinary headers are sent as they are (#122)")
    func ordinaryHeadersAreSent() throws {
        let headers = [
            "Authorization": "Bearer abc", "Content-Type": "application/json", "X_Under.dot~": "a b\tc",
            "Title": "Done ✅", "!#$%&'*+-.^`|0z": "",
        ]
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: headers)
        // Plain ASCII is given to `URLRequest` as written; anything else as
        // its UTF-8 bytes (#130).
        var expected = headers
        expected["Title"] = "Done \u{E2}\u{9C}\u{85}"
        #expect(try #require(HTTPActionRequest(action)).urlRequest.allHTTPHeaderFields == expected)
    }

    // THREAT-MODEL I19
    @Test("A header value is given to URLRequest as its UTF-8 bytes, each as the Latin-1 character (#130)", arguments: [
        "✅ done", "Café", "voilà", "a\u{85}", "a\u{2028}b", "a\u{10D}\u{10A}b", "Ｈｏｓｔ", "CafÃ©", "a \t b", "",
    ])
    func headerValuesAreSentAsUTF8(value: String) throws {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: ["X-A": value])
        let request = try #require(HTTPActionRequest(action))
        let given = try #require(request.urlRequest.value(forHTTPHeaderField: "X-A"))
        // Every character is a byte, so CFNetwork writes these and cuts nothing.
        #expect(given.unicodeScalars.map(\.value) == value.utf8.map { UInt32($0) })
        // Only what's sent is encoded.
        #expect(request.headers == ["X-A": value])
        #expect(action.headers == ["X-A": value])
    }

    // THREAT-MODEL I19
    @Test("Spaces and tabs at the ends of a header value are left off, and nothing else (#130)", arguments: [
        (" a ", "a"), ("\t a \t b \t", "a \t b"), ("   ", ""), (" \u{301} ", "\u{CC}\u{81}"),
        ("a\u{A0}", "a\u{C2}\u{A0}"), ("\u{2028}", "\u{E2}\u{80}\u{A8}"),
    ])
    func headerValuesLoseOuterBlanks(value: String, sent: String) throws {
        let action = NtfyAction(kind: .http, label: "Go", url: "https://a.example/x", headers: ["X-A": value])
        let given = try #require(HTTPActionRequest(action)).urlRequest.value(forHTTPHeaderField: "X-A")
        #expect(given?.unicodeScalars.map(\.value) == sent.unicodeScalars.map(\.value))
    }

    // THREAT-MODEL I19
    @Test("The confirmation names the method, origin, path and label before anything is sent")
    func confirmationText() throws {
        let action = NtfyAction(kind: .http, label: "Open garage", url: "https://home.example/garage", method: "PUT")
        let request = try #require(HTTPActionRequest(action))
        #expect(request.method == "PUT")
        #expect(request.destination == "home.example")
        #expect(request.shownPath == "/garage")
        #expect(request.label.text == "Open garage")
    }

    // THREAT-MODEL I19
    @Test("F-0b6e4b9cc9: the confirmation shows http, a port, the path and the query (#122)", arguments: [
        ("http://nas.local:8123/api/services/x?open=1#frag", "http://nas.local:8123", "/api/services/x?open=1"),
        ("https://nas.local:8443", "nas.local:8443", "/"),
        ("https://nas.local:443?x=1", "nas.local", "/?x=1"),
        ("https://user:pw@nas.local/p?", "nas.local", "/p?"),
        ("https://nas.local/a/../%2e%2e/b;k=v", "nas.local", "/a/../%2e%2e/b;k=v"),
        ("https://nas.local/a\r\nHost: z/\u{202E}é", "nas.local", "/a%0D%0AHost:%20z/%E2%80%AE%C3%A9"),
    ])
    func f_0b6e4b9cc9_originAndPath(url: String, origin: String, path: String) throws {
        let request = try #require(HTTPActionRequest(NtfyAction(kind: .http, label: "Go", url: url)))
        #expect(request.destination == origin)
        #expect(request.shownPath == path)
    }

    // THREAT-MODEL I19
    @Test("F-0b6e4b9cc9: a long path is cut in the middle, and says so (#122)")
    func f_0b6e4b9cc9_longPath() throws {
        func shown(_ path: String) throws -> String {
            try #require(HTTPActionRequest(NtfyAction(kind: .http, label: "Go", url: "https://a.example" + path))).shownPath
        }
        let exact = "/" + String(repeating: "a", count: 63)
        #expect(try shown(exact) == exact)
        let long = "/start/" + String(repeating: "a", count: 100_000) + "?then=delete-all"
        let cut = try shown(long)
        #expect(cut.count == HTTPActionRequest.maxShownPath)
        #expect(cut.hasPrefix("/start/aaa") && cut.contains("a…a") && cut.hasSuffix("?then=delete-all"), "\(cut)")
    }

    // THREAT-MODEL I19, G5
    @Test("F-cce0d298c3: a long host is shown by its end (#122)")
    func f_cce0d298c3_longHost() throws {
        let filler = String(repeating: "w", count: 63)
        let url = "https://nas.local.\(filler).\(filler).\(filler).evil.example/x"
        let request = try #require(HTTPActionRequest(NtfyAction(kind: .http, label: "Go", url: url)))
        #expect(request.destination == "…\(String(repeating: "w", count: 27)).evil.example")
    }

    // THREAT-MODEL I19
    @Test("An address with no clear origin gets no button (#122)", arguments: [
        "https://a.example:99999999999999999999/x", "http://a.example:80000/x", "https://a.example:0/x",
        "https://a..example/x", "https://nas.local%0A%0A.evil.example/x", "https:///x", "https:x",
    ])
    func unclearOrigin(url: String) {
        let action = NtfyAction(kind: .http, label: "Go", url: url)
        #expect(HTTPActionRequest(action) == nil)
        #expect(!action.isShown)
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
