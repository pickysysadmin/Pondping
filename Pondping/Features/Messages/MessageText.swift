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
        // Whatever can't be sent gets no button, an odd method included (#95).
        case .http: httpRequest() != nil
        case .broadcast, .unknown: false
        }
    }

    /// The request an `http` action sends, built the way ntfy documents it:
    /// **POST** unless a method is given, the publisher's headers and body as
    /// is, and nothing of Pondping's own. In particular the server's
    /// credentials are never attached. The action's URL can be any host.
    ///
    /// Two of the publisher's fields could make the confirmation lie, so both
    /// are held to what it says (#95). The method is shown in it, and
    /// `URLRequest` takes any string, so "GET request to safe.example. Sends
    /// a" put a host of the publisher's choosing in front of the real one: a
    /// method that isn't in `httpMethods` is refused. A `Host` header would
    /// reach another site on the confirmed server, so it's dropped.
    func httpRequest() -> URLRequest? {
        guard kind == .http, let string = url, let url = URL(string: string), url.isWebURL else { return nil }
        var request = URLRequest(url: url)
        let method = method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        guard method.isEmpty || Self.httpMethods.contains(method) else { return nil }
        request.httpMethod = method.isEmpty ? "POST" : method
        for (field, value) in headers
            where field.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "host" {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let body, !body.isEmpty {
            request.httpBody = Data(body.utf8)
        }
        return request
    }

    /// The methods an `http` action may use. A list rather than HTTP's token
    /// rule, because `SAFE.EXAMPLE` is a valid token. TRACE and CONNECT are
    /// left out: neither is something a button would do.
    static let httpMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
}

nonisolated extension URL {
    /// `http` or `https`. A `view` action can open other schemes through the
    /// system, but an `http` action is sent by Pondping itself.
    var isWebURL: Bool {
        guard let scheme = scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}
