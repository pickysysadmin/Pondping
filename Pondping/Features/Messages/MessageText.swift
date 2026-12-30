//
//  MessageText.swift
//  Pondping
//

import Foundation

/// ntfy's tag convention (#7): a tag that's an emoji shortcode is drawn as the
/// emoji in front of the title, and every other tag is shown as a word.
///
/// The table is gemoji's alias list, the same one ntfy's web app and ntfy-ios
/// (`ntfy/Assets/emojis.json`) use, so `warning` becomes ⚠️ everywhere. It's
/// bundled as `EmojiAliases.json`, cut down to `alias → emoji`. See
/// ACKNOWLEDGEMENTS.md.
nonisolated enum EmojiTags {

    struct Split: Equatable, Sendable {
        /// In the order the tags arrived, joined with no separator.
        var emoji: String
        var words: [String]
    }

    /// Loaded once, on first use. About 1,900 entries and 41 KB.
    static let table: [String: String] = {
        guard let url = Bundle.main.url(forResource: "EmojiAliases", withExtension: "json"),
              // network-rule: a file in the app bundle, not a network URL.
              let data = try? Data(contentsOf: url),
              let table = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return table
    }()

    static func split(_ tags: [String], table: [String: String] = EmojiTags.table) -> Split {
        var split = Split(emoji: "", words: [])
        for tag in tags {
            if let emoji = table[tag.lowercased()] {
                split.emoji += emoji
            } else if !tag.isEmpty {
                split.words.append(tag)
            }
        }
        return split
    }

    /// The shortcodes drawn as `emoji`, for a search typed as the emoji the
    /// reader sees (#146). Empty for anything else, without looking: the
    /// table is all emoji, so ordinary words can't be in it.
    ///
    /// Compared without U+FE0F, which only asks for the colour form: ⚠ and ⚠️
    /// look the same to the reader, and not every keyboard sends both.
    static func aliases(drawnAs emoji: String, table: [String: String] = EmojiTags.table) -> Set<String> {
        func plain(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value != 0xFE0F }))
        }
        guard emoji.unicodeScalars.contains(where: { !$0.isASCII }) else { return [] }
        let wanted = plain(emoji)
        return Set(table.filter { plain($0.value) == wanted }.keys)
    }
}

/// Plain-text bodies (not `text/markdown`, #7) with their URLs made tappable.
///
/// Every ntfy client links bare URLs in plain text, and a monitoring message's
/// whole point is often the link in it. Done with `NSDataDetector` rather than
/// by parsing as markdown, which would eat `*`, `_` and `#` the publisher
/// meant literally.
nonisolated enum PlainText {

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func linkified(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard let detector else { return attributed }
        let whole = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, range: whole) {
            guard let url = match.url,
                  let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed)
            else { continue }
            attributed[lower..<upper].link = url
        }
        return attributed
    }

    /// Every link in `text`, with the words it's on, in reading order (#22).
    /// A link split across styles (`[**bold** text](…)`) is one run of the
    /// `link` attribute, so it's one link.
    static func links(in text: AttributedString) -> [(title: String, url: URL)] {
        text.runs[\.link].compactMap { url, range in
            url.map { (String(text[range].characters), $0) }
        }
    }
}

/// What a row shows, worked out once per load rather than on every draw
/// (#7). A markdown preview means a parse, and a list redraws often.
nonisolated struct MessageRow: Identifiable, Hashable, Sendable {
    let message: MessageSnapshot
    /// The title with its emoji in front, or the first line of the body when
    /// the message has no title (ntfy's own fallback).
    let headline: String
    /// The body as one line of plain text, or nil when the headline already
    /// is the body.
    let preview: String?
    let tagWords: [String]

    var id: MessageID { message.id }
    var time: Date { message.time }

    /// The most of a body a row reads (#104, F-5b75463d3c, F-a90e06fb59).
    ///
    /// **Why not all of it.** A row draws three lines of headline and two of
    /// preview, but parsed the whole stored body, up to 32 KB, for each of
    /// the 500 rows in a page. A 32 KB body of nested lists takes about 0.4 s
    /// and a hundred megabytes; 1 KB of it takes about 10 ms. The detail
    /// still parses the whole body, and so does the notification extension
    /// (#92 settled that).
    static let previewBytes = 1_024

    /// A row for each message, reusing the ones that haven't changed.
    ///
    /// **The only way the app makes a row, off the main actor (#104,
    /// F-5b75463d3c; #120, F-1263c9d22d).** A markdown row is a parse, and a
    /// page is 500 of them. `previewBytes` bounds each one, but a page
    /// crafted to be slow still adds up to seconds, which froze the app at
    /// every launch. It was the message list's own until the menu bar extra
    /// turned out to build ten rows on the main actor at every reload.
    /// `scripts/check-decisions.sh` fails on a `MessageRow(` anywhere else.
    @concurrent
    static func rows(
        for messages: [MessageSnapshot],
        reusing cache: [MessageID: MessageRow]
    ) async -> [MessageID: MessageRow] {
        var rows: [MessageID: MessageRow] = [:]
        rows.reserveCapacity(messages.count)
        for message in messages {
            let cached = cache[message.id].flatMap { $0.message == message ? $0 : nil }
            rows[message.id] = cached ?? MessageRow(message)
        }
        return rows
    }

    /// The title with its emoji in front, or nil when there's no title. No
    /// parse, so the detail can ask for it on every draw.
    static func title(of message: MessageSnapshot, tags: EmojiTags.Split) -> String? {
        let title = message.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }
        return tags.emoji.isEmpty ? title : "\(tags.emoji) \(title)"
    }

    /// `rows(for:reusing:)` is how the app makes one.
    init(_ message: MessageSnapshot, table: [String: String] = EmojiTags.table) {
        self.message = message
        let tags = EmojiTags.split(message.tags, table: table)
        tagWords = tags.words

        let start = StoredMessageLimits.truncated(message.body, maxBytes: Self.previewBytes)
        let body = message.isMarkdown ? MarkdownDocument.plainText(from: start) : start
        var flattened = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        // So VoiceOver, which reads all of it, says it isn't the whole body.
        if start.utf8.count < message.body.utf8.count { flattened += "…" }

        if let title = Self.title(of: message, tags: tags) {
            headline = title
            preview = flattened.isEmpty ? nil : flattened
        } else {
            let base = flattened.isEmpty ? "Untitled" : flattened
            headline = tags.emoji.isEmpty ? base : "\(tags.emoji) \(base)"
            preview = nil
        }
    }
}

// MARK: - Actions

nonisolated extension NtfyAction {

    /// The buttons Pondping shows. `broadcast` is an Android intent, and an
    /// unknown kind is from a newer server, so neither gets a button.
    var isShown: Bool {
        switch kind {
        case .view, .copy: true
        // Whatever can't be sent gets no button (#95, #122).
        case .http: HTTPActionRequest(self) != nil
        case .broadcast, .unknown: false
        }
    }
}

/// An `http` action's request, checked (#122). Built the way ntfy documents
/// it: **POST** unless a method is given, the publisher's headers and body as
/// is (header values as UTF-8, #130), and nothing of Pondping's own. In particular the server's credentials
/// are never attached. The action's URL can be any host.
///
/// **One value for the confirmation and the send.** The reader is asked about
/// this, and this is what goes, so the two can't disagree. It can only be made
/// by checking, and it isn't made at all when any part is refused: a request
/// with some of the publisher's parts left out isn't the one they asked for,
/// and the action gets no button.
///
/// - The method is one of `methods` (#95). It's shown in the confirmation, and
///   `URLRequest` takes any string, so "GET request to safe.example. Sends a"
///   put a host of the publisher's choosing in front of the real one.
/// - The URL has a `WebOrigin`: `http` or `https`, and a host and port that
///   are clear (#121). That's what the confirmation shows.
/// - The headers pass `allows(_:)`, so they're headers and nothing else.
nonisolated struct HTTPActionRequest: Sendable, Identifiable {

    /// One asking, for the sheet.
    let id = UUID()
    let label: ForeignName
    let method: String
    let url: URL
    /// Where `url` goes, which is what the reader is asked about.
    let origin: WebOrigin
    /// The path and query as they go on the request line: printable ASCII,
    /// with everything else percent-escaped.
    let target: String
    let headers: [String: String]
    let body: Data?

    /// The methods an `http` action may use. A list rather than HTTP's token
    /// rule, because `SAFE.EXAMPLE` is a valid token. TRACE and CONNECT are
    /// left out: neither is something a button would do.
    static let methods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    /// Headers that say where a request goes, where it ends or what it does.
    /// `Host` reaches another site on the confirmed server (#95), the next
    /// three change what the server takes the request to be, and the method
    /// overrides make some servers treat a confirmed `POST` as a `DELETE`
    /// (#129). An action can use `PUT`, `PATCH` or `DELETE` itself.
    ///
    /// `X-Original-URL` and `X-Rewrite-URL` replace the path on some servers
    /// and proxies, and `X-Forwarded-Host` the host, so the request would act
    /// somewhere other than the confirmation says (#138, F-0aa33a7b43).
    ///
    /// `Keep-Alive` and `Proxy-Connection` are here because over HTTP/2
    /// CFNetwork leaves them out, says nothing and sends the rest (#133), and
    /// the app can't know which protocol a request will use. `Upgrade` and
    /// `TE` aren't: they're never left out.
    ///
    /// **Known names only.** A server may obey an override under another name,
    /// or from a form's `_method` field, and neither is looked for.
    static let refusedHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection",
        "keep-alive", "proxy-connection",
        "x-http-method-override", "x-http-method", "x-method-override",
        "x-original-url", "x-rewrite-url", "x-forwarded-host",
    ]

    /// The most of a path that's shown. Room for a webhook's address, and
    /// short enough to leave the buttons on an iPhone's screen.
    static let maxShownPath = 64

    /// Nil unless the action is an `http` one and every part of it passes.
    init?(_ action: NtfyAction) {
        guard action.kind == .http, let string = action.url, let url = URL(string: string),
              let origin = WebOrigin(url),
              let components = URLComponents(string: url.absoluteString) else { return nil }
        let method = action.method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        guard method.isEmpty || Self.methods.contains(method), Self.allows(action.headers) else { return nil }
        var target = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { target += "?" + query }
        // `URL` escapes everything else already. Checked, so that the line the
        // reader sees can't break or reorder itself whatever `URL` does.
        guard target.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        label = action.label
        self.method = method.isEmpty ? "POST" : method
        self.url = url
        self.origin = origin
        self.target = target
        headers = action.headers
        body = action.body.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
    }

    /// Whether every header is one, and none is in `refusedHeaders` (#122,
    /// X-6836ee2aec).
    ///
    /// **CFNetwork writes a name as it's given**, so one holding CR LF added a
    /// `Host` line, and one holding a blank line sent a second request (seen
    /// on macOS 27.3). A name must be a token (RFC 9110, 5.6.2): no spaces
    /// around it, no colon, ASCII only. A value may hold no control byte but
    /// a tab (5.5). CR, LF and NUL add or cut lines; over HTTP/2 CFNetwork
    /// leaves out the whole header for any of the others and says nothing
    /// (#130). They're looked for in the bytes: those are what `asSent` puts
    /// on the wire, and Swift reads CR LF as one character that equals
    /// neither CR nor LF.
    ///
    /// Two names that differ only in case are one header to `URLRequest`, and
    /// which value won would depend on the dictionary's order.
    static func allows(_ headers: [String: String]) -> Bool {
        var seen: Set<String> = []
        return headers.allSatisfy { name, value in
            !name.isEmpty && name.utf8.allSatisfy(isTokenByte)
                && !refusedHeaders.contains(asAServerMayReadIt(name))
                && seen.insert(name.lowercased()).inserted
                && !value.utf8.contains { ($0 < 0x20 && $0 != 0x09) || $0 == 0x7F }
        }
    }

    /// A token's name in lower case, with every mark in it read as a hyphen,
    /// for `refusedHeaders` (#129). CGI, WSGI, Rack and PHP hand an app
    /// `HTTP_X_HTTP_METHOD_OVERRIDE` for `X_HTTP_Method_Override` as for the
    /// hyphenated name, and some older gateways did the same with `.` and
    /// other marks. A name with a space, a control character or a letter
    /// outside ASCII never gets this far.
    private static func asAServerMayReadIt(_ name: String) -> String {
        String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    }

    /// RFC 9110's `tchar`.
    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "a")...UInt8(ascii: "z"): true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }

    /// A header's value as `URLRequest` must be given it for the publisher's
    /// UTF-8 to reach the server (#130).
    ///
    /// **CFNetwork writes a value as Latin-1, and cuts it at the first
    /// character that isn't**: `✅ done` went out empty, and `é` as one byte
    /// that ntfy shows as `�`. So each byte is passed as the Latin-1
    /// character with its number. Seen on iOS and macOS 27.3, over HTTP/1.1
    /// and HTTP/2: every byte `allows` lets through arrives as it is.
    ///
    /// **Spaces and tabs at either end are left off.** They aren't part of a
    /// value (RFC 9110, 5.5), and over HTTP/2 CFNetwork leaves out the whole
    /// header of a value that has them.
    private static func asSent(_ value: String) -> String {
        let isBlank: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 }
        let bytes = value.utf8.drop(while: isBlank).reversed().drop(while: isBlank).reversed()
        return String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }

    /// What's sent. `headers` stays the publisher's text; only this is
    /// encoded.
    var urlRequest: URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (field, value) in headers {
            request.setValue(Self.asSent(value), forHTTPHeaderField: field)
        }
        request.httpBody = body
        return request
    }

    // MARK: - The confirmation

    /// The origin as `WebOrigin` shows it.
    var destination: String { origin.shown }

    /// `target`, cut in the middle when it's long: the beginning says what's
    /// called, and the end often says what's done. `…` is only ever the app's,
    /// since `target` is ASCII.
    var shownPath: String {
        guard target.count > Self.maxShownPath else { return target }
        let tail = 23
        return target.prefix(Self.maxShownPath - tail - 1) + "…" + target.suffix(tail)
    }
}
