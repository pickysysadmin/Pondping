//
//  ReadingSession.swift
//  Pondping
//

import Foundation

/// Where the reader was, so a cold launch can put them back there (#5).
/// Adapted from Pondscroll's `ReadingSession`.
///
/// iOS kills a backgrounded app whenever it wants the memory, so switching
/// away and back is often a cold launch. Nothing in `RootView`'s `@State`
/// survives that, so the values that say what was on screen are written down
/// as they change.
///
/// **Device-local.** This is about the screen in front of you, and Pondping
/// has no sync anyway (#20). It goes through `SettingsStoring` so a test can
/// hold it in memory and a UI-test run gets its own scratch suite.
///
/// The open message joined in #7, as Pondscroll stores its open article.
/// The sticky message isn't stored: restoring the open message pushes it again,
/// and opening it is what makes it sticky.
nonisolated struct ReadingSession: Sendable, Equatable {
    /// Pane 1's selection. Nil means the launch state, where no row is
    /// selected and the detail column falls back to Unread.
    var scope: MessageScope?
    /// Pane 2's Unread/All filter.
    var readFilter: ReadFilter?
    /// The message the detail view had open (#7).
    var openMessageID: MessageID?

    static let empty = ReadingSession()
}

/// Pane 2's filter: only unread messages, or everything stored.
nonisolated enum ReadFilter: String, Sendable, CaseIterable {
    case unread
    case all
}

/// Reads and writes `ReadingSession` one field at a time.
///
/// **Granular setters rather than one `save(_:)`.** `RootView` owns the scope
/// and Pane 2 owns the filter. A whole-struct save from either would need to
/// read the other back first, which is a lost update waiting for a race.
nonisolated struct ReadingSessionStore: Sendable {

    private enum Key {
        static let scope = "ca.pickysysadmin.Pondping.session.scope"
        static let readFilter = "ca.pickysysadmin.Pondping.session.readFilter"
        static let openMessage = "ca.pickysysadmin.Pondping.session.openMessage"
    }

    private let storage: any SettingsStoring

    init(storage: any SettingsStoring) {
        self.storage = storage
    }

    func load() -> ReadingSession {
        ReadingSession(
            scope: storage.string(forKey: Key.scope).flatMap(Self.scope(from:)),
            readFilter: storage.string(forKey: Key.readFilter).flatMap(ReadFilter.init(rawValue:)),
            openMessageID: storage.string(forKey: Key.openMessage).flatMap(Self.messageID(from:))
        )
    }

    func setScope(_ scope: MessageScope?) {
        storage.setString(scope.map(Self.string(from:)), forKey: Key.scope)
    }

    func setReadFilter(_ filter: ReadFilter) {
        storage.setString(filter.rawValue, forKey: Key.readFilter)
    }

    func setOpenMessageID(_ id: MessageID?) {
        storage.setString(id.map(Self.string(from:)), forKey: Key.openMessage)
    }

    /// For when what the session names stops existing, such as a deleted
    /// subscription (#6).
    func clear() {
        setScope(nil)
        setOpenMessageID(nil)
        storage.setString(nil, forKey: Key.readFilter)
    }

    // MARK: - Encoding

    /// A string, because `SettingsStoring` stores strings. A subscription is
    /// `subscription:<uuid>`. Its UUID is the store's own id, not the ntfy
    /// topic, so a rename or two servers with the same topic can't confuse it.
    static func string(from scope: MessageScope) -> String {
        switch scope {
        case .all: "all"
        case .subscription(let id): "subscription:\(id.uuidString)"
        case .priority(let priority): "priority:\(priority)"
        }
    }

    /// Nil for anything this build doesn't recognise, such as a scope written
    /// by a future version. The caller falls back to the launch state, which is
    /// a worse restore and not a broken app.
    static func scope(from string: String) -> MessageScope? {
        if string == "all" { return .all }
        // Only ntfy's 1–5. Whether that inbox is still turned on is the
        // restore's question (#41), not the decoder's.
        let priorityPrefix = "priority:"
        if string.hasPrefix(priorityPrefix) {
            guard let priority = Int(string.dropFirst(priorityPrefix.count)), PriorityInbox(rawValue: priority) != nil
            else { return nil }
            return .priority(priority)
        }
        let prefix = "subscription:"
        guard string.hasPrefix(prefix),
              let id = UUID(uuidString: String(string.dropFirst(prefix.count)))
        else { return nil }
        return .subscription(id)
    }

    /// `<subscription uuid>/<ntfy id>`. A slash can't appear in either half:
    /// a UUID string has none, and ntfy ids are `[A-Za-z0-9]`.
    static func string(from id: MessageID) -> String {
        "\(id.subscriptionID.uuidString)/\(id.ntfyID)"
    }

    static func messageID(from string: String) -> MessageID? {
        let parts = string.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let subscription = UUID(uuidString: String(parts[0])), !parts[1].isEmpty
        else { return nil }
        return MessageID(subscriptionID: subscription, ntfyID: String(parts[1]))
    }
}
