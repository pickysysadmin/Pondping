//
//  NtfyMessage.swift
//  Pondping
//

import Foundation

/// One line of an ntfy subscribe response: a message, or one of the control
/// events the stream interleaves with messages (#3).
///
/// Mirrors `model.Message` in the ntfy server (`model/message.go`) rather than
/// the docs page alone, because the server has grown fields the docs table
/// lags on: `sequence_id`, `poll_id`, the `copy` action and the
/// `message_delete` and `message_clear` events. Field parsing follows ntfy-ios
/// (`ntfy/Utils/ApiService.swift`, MIT, see ACKNOWLEDGEMENTS.md).
///
/// Decoding is deliberately forgiving. Unknown keys are ignored, unknown
/// events and action types decode to `.unknown`, and one malformed action is
/// dropped instead of failing the message. A message that can't be decoded
/// is lost, and a newer server must never make an older Pondping lose
/// messages.
///
/// The coding is hand-written so `time` and `expires` stay Unix seconds on the
/// wire both ways. That lets an encoded message double as a fixture, and lets
/// #4 keep the raw JSON if it wants to.
nonisolated struct NtfyMessage: Codable, Sendable, Hashable, Identifiable {

    var id: String
    /// Groups the updates of one logical notification. The server leaves it
    /// out when it equals `id`, so read `effectiveSequenceID` instead.
    var sequenceID: String?
    var time: Date
    /// When the server drops the message from its cache. Absent on
    /// `open` and `keepalive`, and irrelevant to how long Pondping keeps it
    /// (that's local retention, #11).
    var expires: Date?
    var event: NtfyEvent
    /// One topic, or for `open` and `keepalive` on a multi-topic stream, the
    /// comma-separated list.
    var topic: String
    var title: String?
    var message: String?
    /// 1 (min) to 5 (max). The server omits the default, 3.
    var priority: Int?
    var tags: [String]
    /// Kept as text rather than `URL`: a publisher can put anything here, and
    /// a string `URL(string:)` rejects must not fail the whole message.
    var click: String?
    var icon: String?
    var actions: [NtfyAction]
    var attachment: NtfyAttachment?
    var pollID: String?
    /// Empty for plain text, or `text/markdown`.
    var contentType: String?
    /// Empty for UTF-8, or `base64` when the body was binary.
    var encoding: String?
    /// The publisher's critical-alert options (#15), from ntfy PR 1908's
    /// `X-Apple-Critical`, `X-Apple-Sound` and `X-Apple-Volume`. Nil when the
    /// publisher didn't set `X-Apple-Critical`, and on every server without
    /// that PR. Only the Notification Service Extension reads it, straight
    /// from the fetched message, so it isn't stored.
    var apple: NtfyAppleOptions?

    init(
        id: String,
        sequenceID: String? = nil,
        time: Date,
        expires: Date? = nil,
        event: NtfyEvent = .message,
        topic: String,
        title: String? = nil,
        message: String? = nil,
        priority: Int? = nil,
        tags: [String] = [],
        click: String? = nil,
        icon: String? = nil,
        actions: [NtfyAction] = [],
        attachment: NtfyAttachment? = nil,
        pollID: String? = nil,
        contentType: String? = nil,
        encoding: String? = nil,
        apple: NtfyAppleOptions? = nil
    ) {
        self.id = id
        self.sequenceID = sequenceID
        self.time = time
        self.expires = expires
        self.event = event
        self.topic = topic
        self.title = title
        self.message = message
        self.priority = priority
        self.tags = tags
        self.click = click
        self.icon = icon
        self.actions = actions
        self.attachment = attachment
        self.pollID = pollID
        self.contentType = contentType
        self.encoding = encoding
        self.apple = apple
    }

    // MARK: Derived

    var effectiveSequenceID: String { sequenceID ?? id }

    /// The priority with the server's default filled in, clamped so an
    /// out-of-range value can't index past a five-entry table.
    var effectivePriority: Int { min(max(priority ?? 3, 1), 5) }

    /// `content_type` may carry parameters (`text/markdown; charset=utf-8`).
    var isMarkdown: Bool {
        contentType?
            .split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() == "text/markdown"
    }

    var isBase64Encoded: Bool { encoding?.lowercased() == "base64" }

    var clickURL: URL? { click.flatMap { URL(string: $0) } }
    var iconURL: URL? { icon.flatMap { URL(string: $0) } }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case id, time, expires, event, topic, title, message, priority, tags
        case click, icon, actions, attachment, encoding, apple
        case sequenceID = "sequence_id"
        case pollID = "poll_id"
        case contentType = "content_type"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sequenceID = try c.decodeIfPresent(String.self, forKey: .sequenceID).nonEmpty
        time = Date(timeIntervalSince1970: TimeInterval(try c.decode(Int64.self, forKey: .time)))
        expires = try c.decodeIfPresent(Int64.self, forKey: .expires)
            .map { Date(timeIntervalSince1970: TimeInterval($0)) }
        event = try c.decode(NtfyEvent.self, forKey: .event)
        topic = try c.decodeIfPresent(String.self, forKey: .topic) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title).nonEmpty
        message = try c.decodeIfPresent(String.self, forKey: .message)
        priority = try c.decodeIfPresent(Int.self, forKey: .priority)
        tags = try c.decodeIfPresent(TagList.self, forKey: .tags)?.tags ?? []
        click = try c.decodeIfPresent(String.self, forKey: .click).nonEmpty
        icon = try c.decodeIfPresent(String.self, forKey: .icon).nonEmpty
        actions = try c.decodeIfPresent(ActionList.self, forKey: .actions)?.actions ?? []
        attachment = try? c.decodeIfPresent(NtfyAttachment.self, forKey: .attachment)
        pollID = try c.decodeIfPresent(String.self, forKey: .pollID).nonEmpty
        contentType = try c.decodeIfPresent(String.self, forKey: .contentType).nonEmpty
        encoding = try c.decodeIfPresent(String.self, forKey: .encoding).nonEmpty
        // `try?`: the PR isn't merged, so its shape can still change, and a
        // changed shape must cost the critical alert, never the message.
        apple = try? c.decodeIfPresent(NtfyAppleOptions.self, forKey: .apple)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(sequenceID, forKey: .sequenceID)
        try c.encode(time.wholeUnixSeconds, forKey: .time)
        try c.encodeIfPresent(expires.map(\.wholeUnixSeconds), forKey: .expires)
        try c.encode(event, forKey: .event)
        try c.encode(topic, forKey: .topic)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(message, forKey: .message)
        try c.encodeIfPresent(priority, forKey: .priority)
        if !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        try c.encodeIfPresent(click, forKey: .click)
        try c.encodeIfPresent(icon, forKey: .icon)
        if !actions.isEmpty { try c.encode(actions, forKey: .actions) }
        try c.encodeIfPresent(attachment, forKey: .attachment)
        try c.encodeIfPresent(pollID, forKey: .pollID)
        try c.encodeIfPresent(contentType, forKey: .contentType)
        try c.encodeIfPresent(encoding, forKey: .encoding)
        try c.encodeIfPresent(apple, forKey: .apple)
    }
}

/// The `apple` object a server with ntfy PR 1908 adds to a message whose
/// publisher set `X-Apple-Critical` (#15). As of 2026-11 that PR is open and
/// unreleased, so this follows its docs: `{"critical":true,"volume":0.8}`,
/// plus an optional `sound` name.
///
/// Every field is optional and read on its own, so a value of the wrong type
/// drops that field rather than the object. What the fields *mean* for a
/// notification is `CriticalAlerts.decision`'s, not this type's.
nonisolated struct NtfyAppleOptions: Codable, Sendable, Hashable {
    /// The publisher's explicit answer. True asks for a critical alert at any
    /// priority, false refuses one even at priority 5.
    var critical: Bool?
    /// A sound name. Pondping ships no critical sounds, so it's kept for
    /// completeness and otherwise ignored: every critical alert plays the
    /// system's default critical sound.
    var sound: String?
    /// 0 (exclusive) to 1. Anything else is replaced by 1 when used.
    var volume: Double?

    init(critical: Bool? = nil, sound: String? = nil, volume: Double? = nil) {
        self.critical = critical
        self.sound = sound
        self.volume = volume
    }

    private enum CodingKeys: String, CodingKey {
        case critical, sound, volume
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        critical = try? c.decodeIfPresent(Bool.self, forKey: .critical)
        sound = (try? c.decodeIfPresent(String.self, forKey: .sound)).nonEmpty
        volume = try? c.decodeIfPresent(Double.self, forKey: .volume)
    }
}

/// The `event` field.
///
/// Open-ended on purpose: the server added `message_delete` and
/// `message_clear` after the docs were written, and the next event it adds
/// must arrive as `.unknown` rather than as a decoding failure.
nonisolated enum NtfyEvent: Sendable, Hashable, Codable {
    case open
    case keepalive
    case message
    /// The publisher deleted the message with this `sequence_id`. Sync
    /// deletes the stored row (#6).
    case messageDelete
    /// The publisher cleared (dismissed) the message with this `sequence_id`.
    /// Sync marks the stored row read (#6).
    case messageClear
    /// Only sent to an upstream server. A client sees one if it subscribes to
    /// the upstream itself, so it's modelled rather than treated as unknown.
    case pollRequest
    case unknown(String)

    init(rawValue: String) {
        switch rawValue {
        case "open": self = .open
        case "keepalive": self = .keepalive
        case "message": self = .message
        case "message_delete": self = .messageDelete
        case "message_clear": self = .messageClear
        case "poll_request": self = .pollRequest
        default: self = .unknown(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .open: "open"
        case .keepalive: "keepalive"
        case .message: "message"
        case .messageDelete: "message_delete"
        case .messageClear: "message_clear"
        case .pollRequest: "poll_request"
        case .unknown(let raw): raw
        }
    }

    /// `open` and `keepalive` only prove the connection is alive. They aren't
    /// content, and their IDs must never become a `since` marker.
    var isControl: Bool { self == .open || self == .keepalive }

    init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// An action button (`actions[]`).
///
/// One flat struct rather than an enum with a payload per kind, because the
/// server's `Action` is flat, and some fields (`url`, `clear`) are shared.
nonisolated struct NtfyAction: Codable, Sendable, Hashable {

    nonisolated enum Kind: Sendable, Hashable, Codable {
        case view, http, broadcast, copy
        case unknown(String)

        init(rawValue: String) {
            switch rawValue.lowercased() {
            case "view": self = .view
            case "http": self = .http
            case "broadcast": self = .broadcast
            case "copy": self = .copy
            default: self = .unknown(rawValue)
            }
        }

        var rawValue: String {
            switch self {
            case .view: "view"
            case .http: "http"
            case .broadcast: "broadcast"
            case .copy: "copy"
            case .unknown(let raw): raw
            }
        }

        var fallbackLabel: ForeignName {
            switch self {
            case .view: "Open Link"
            case .http: "Send Request"
            case .copy: "Copy"
            case .broadcast, .unknown: "Action"
            }
        }

        init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(rawValue)
        }
    }

    var id: String?
    var kind: Kind
    /// Falls back to what the button does when the publisher's has nothing
    /// to show: a button with no name, over a request, is worse (#115).
    var label: ForeignName
    /// Dismiss the notification once the action succeeds.
    var clear: Bool
    /// `view` and `http`.
    var url: String?
    /// `http`. The server's default is **POST**, not GET.
    var method: String?
    var headers: [String: String]
    var body: String?
    /// `broadcast` is Android-only. Decoded so it round-trips, never acted on.
    var intent: String?
    var extras: [String: String]
    /// `copy`: the text to put on the clipboard.
    var value: String?

    init(
        id: String? = nil,
        kind: Kind,
        label: String,
        clear: Bool = false,
        url: String? = nil,
        method: String? = nil,
        headers: [String: String] = [:],
        body: String? = nil,
        intent: String? = nil,
        extras: [String: String] = [:],
        value: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = ForeignName(label) ?? kind.fallbackLabel
        self.clear = clear
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.intent = intent
        self.extras = extras
        self.value = value
    }

    var effectiveMethod: String { method?.uppercased() ?? "POST" }

    private enum CodingKeys: String, CodingKey {
        case id, label, clear, url, method, headers, body, intent, extras, value
        case kind = "action"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id).nonEmpty
        kind = try c.decode(Kind.self, forKey: .kind)
        label = ForeignName(try c.decode(String.self, forKey: .label)) ?? kind.fallbackLabel
        clear = try c.decodeIfPresent(Bool.self, forKey: .clear) ?? false
        url = try c.decodeIfPresent(String.self, forKey: .url).nonEmpty
        method = try c.decodeIfPresent(String.self, forKey: .method).nonEmpty
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        body = try c.decodeIfPresent(String.self, forKey: .body).nonEmpty
        intent = try c.decodeIfPresent(String.self, forKey: .intent).nonEmpty
        extras = try c.decodeIfPresent([String: String].self, forKey: .extras) ?? [:]
        value = try c.decodeIfPresent(String.self, forKey: .value).nonEmpty
        // Drops the action, not some headers: a request with part of them
        // isn't the one the publisher asked for (#105).
        guard headers.count <= Self.maxFields, extras.count <= Self.maxFields else {
            throw DecodingError.dataCorruptedError(forKey: .headers, in: c, debugDescription: "too many fields")
        }
    }

    /// The most headers, and extras, an action may have (#105). A dictionary
    /// entry takes many times its size on the wire, and a stream holds up to
    /// 64 decoded lines (X-932ea824b7).
    static let maxFields = 100

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(label.text, forKey: .label)
        try c.encode(clear, forKey: .clear)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(method, forKey: .method)
        if !headers.isEmpty { try c.encode(headers, forKey: .headers) }
        try c.encodeIfPresent(body, forKey: .body)
        try c.encodeIfPresent(intent, forKey: .intent)
        if !extras.isEmpty { try c.encode(extras, forKey: .extras) }
        try c.encodeIfPresent(value, forKey: .value)
    }
}

/// `attachment`. The URL usually stops working when `expires` passes, which is
/// why #10 downloads the file instead of keeping only the link.
nonisolated struct NtfyAttachment: Codable, Sendable, Hashable {
    var name: ForeignName
    /// MIME type, when the server could tell.
    var type: String?
    /// Bytes. Absent for an external URL attachment.
    var size: Int64?
    /// Absent for an external URL attachment, which the server doesn't host.
    var expires: Date?
    var url: String

    init(name: String, type: String? = nil, size: Int64? = nil, expires: Date? = nil, url: String) {
        self.name = ForeignName(name, maxLength: ForeignName.maxFileNameLength) ?? "attachment"
        self.type = type
        self.size = size
        self.expires = expires
        self.url = url
    }

    var fileURL: URL? { URL(string: url) }

    private enum CodingKeys: String, CodingKey {
        case name, type, size, expires, url
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        let limit = ForeignName.maxFileNameLength
        name = ForeignName(try c.decodeIfPresent(String.self, forKey: .name), maxLength: limit)
            ?? ForeignName(URL(string: url)?.lastPathComponent, maxLength: limit)
            ?? "attachment"
        type = try c.decodeIfPresent(String.self, forKey: .type).nonEmpty
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        expires = try c.decodeIfPresent(Int64.self, forKey: .expires)
            .map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name.text, forKey: .name)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(expires.map(\.wholeUnixSeconds), forKey: .expires)
        try c.encode(url, forKey: .url)
    }
}

// Both lists stop at what the store keeps (`StoredMessageLimits`), counting
// the elements read and not only the ones kept (#105). 1 MiB holds 260,000
// one-letter tags, or as many bad actions, each a failed decode.

nonisolated private struct TagList: Decodable {
    var tags: [String] = []

    init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd, tags.count < StoredMessageLimits.maxTags {
            tags.append(try c.decode(String.self))
        }
    }
}

/// Decodes the actions it can and skips the ones it can't, so one bad action
/// button can't cost the user the message it's attached to.
nonisolated private struct ActionList: Decodable {
    var actions: [NtfyAction] = []

    init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        for _ in 0..<StoredMessageLimits.maxActions where !c.isAtEnd {
            if let action = try? c.decode(NtfyAction.self) {
                actions.append(action)
            } else {
                // Step past the bad one, or the rest are never reached.
                _ = try? c.decode(Skip.self)
            }
        }
    }

    /// Accepts any JSON value, so skipping always advances the container.
    /// A plain `struct Skip: Decodable {}` throws on a non-object element.
    private struct Skip: Decodable {
        init(from decoder: any Decoder) throws {}
    }
}

nonisolated private extension Optional where Wrapped == String {
    /// The server omits empty strings (`omitempty`), but other servers and
    /// hand-written JSON don't always. Treat "" and absent alike.
    var nonEmpty: String? {
        guard let self, !self.isEmpty else { return nil }
        return self
    }
}
