//
//  Retention.swift
//  Pondping
//

import Foundation

// Retention and auto-prune (#11). Adapted from Pondscroll's `RetentionPolicy`.
//
// Nonisolated and `Sendable`: the store actor applies these, and the module
// defaults to `@MainActor` isolation.

/// How long a message is kept, like the ntfy web app's "Delete notifications".
///
/// **"Never" means never delete.** That's the ntfy meaning, and the opposite
/// of Pondscroll's `RetentionPolicy.never` ("drop read articles at the next
/// sync"). Don't copy one over the other.
///
/// The raw value is the day count, and `never` is `-1`. That's the value a
/// subscription's `retentionOverrideDays` column holds, so an override needs
/// no schema change: nil there means "use the app-wide setting".
nonisolated enum MessageRetention: Int, CaseIterable, Identifiable, Sendable {
    case never = -1
    case oneDay = 1
    case oneWeek = 7
    case oneMonth = 30
    case threeMonths = 91
    case sixMonths = 182
    case oneYear = 365

    var id: Int { rawValue }

    /// Never, so nothing disappears until the reader picks a schedule
    /// (architecture principle 3). The app kept everything before #11, and
    /// a default that deletes can't be undone.
    static let `default` = MessageRetention.never

    /// Nil for `never`.
    var days: Int? { self == .never ? nil : rawValue }

    /// A message must be at least this new to survive. Nil for `never`: the
    /// caller skips the work rather than passing a date in the distant past,
    /// which would still walk every row.
    func cutoff(from now: Date) -> Date? {
        days.map { now.addingTimeInterval(-Double($0) * 86_400) }
    }

    var title: String {
        switch self {
        case .never: "Never"
        case .oneDay: "1 Day"
        case .oneWeek: "1 Week"
        case .oneMonth: "1 Month"
        case .threeMonths: "3 Months"
        case .sixMonths: "6 Months"
        case .oneYear: "1 Year"
        }
    }

    /// Maps any stored day count onto a case.
    ///
    /// #4 stored overrides as free day counts, clamping negatives to 0. A
    /// number no case names snaps to the nearest one, ties going to the longer
    /// window, as in Pondscroll: rounding up keeps messages, rounding down
    /// deletes them, and only one of those can be undone. Any negative value
    /// is read as Never, for the same reason.
    init(storedDays days: Int) {
        if let exact = MessageRetention(rawValue: days) {
            self = exact
            return
        }
        if days < 0 {
            self = .never
            return
        }
        let durations = Self.allCases.filter { $0 != .never }
        self = durations.min { lhs, rhs in
            let left = abs(lhs.rawValue - days)
            let right = abs(rhs.rawValue - days)
            return left == right ? lhs.rawValue > rhs.rawValue : left < right
        } ?? .default
    }
}

/// How long a downloaded attachment is kept, so large files can go before
/// their message (#11). The message's own row stays.
nonisolated enum AttachmentRetention: String, CaseIterable, Identifiable, Sendable {
    /// The file goes with its message (#10's behaviour).
    case sameAsMessages
    case oneDay
    case oneWeek
    case oneMonth
    case threeMonths

    var id: String { rawValue }

    static let `default` = AttachmentRetention.sameAsMessages

    /// Nil for `sameAsMessages`. A longer setting than the message's own
    /// retention changes nothing, since a file never outlasts its message.
    var days: Int? {
        switch self {
        case .sameAsMessages: nil
        case .oneDay: 1
        case .oneWeek: 7
        case .oneMonth: 30
        case .threeMonths: 91
        }
    }

    var title: String {
        switch self {
        case .sameAsMessages: "Same as Messages"
        case .oneDay: "1 Day"
        case .oneWeek: "1 Week"
        case .oneMonth: "1 Month"
        case .threeMonths: "3 Months"
        }
    }
}

/// Everything a prune needs to know, in one value the store applies with an
/// injected `now`, so tests can move the clock.
nonisolated struct RetentionRules: Sendable, Equatable {
    var messages: MessageRetention = .default
    var attachments: AttachmentRetention = .default
    /// On by default. An unread message is one the reader hasn't got to yet,
    /// which is exactly what they'd notice missing (Pondscroll's rule). It
    /// protects the message's attachment too.
    var keepsUnread = true
    /// The most messages one topic keeps, whatever its retention (#52).
    /// Without it, the default of Never let a publisher grow the shared store
    /// without limit, and search loads a topic's rows into memory.
    var messagesPerTopic = RetentionRules.defaultMessagesPerTopic

    /// 10,000: the size #23 measured paging at (about 60 ms a page), a few MB
    /// of store, and years of a normal topic's alerts. Past it the oldest read
    /// messages go first, then the oldest unread ones, **even with
    /// `keepsUnread` on**: a flood is all unread, so a cap that spared unread
    /// messages wouldn't bound anything (Eric's call, 2026-12-16). Settings
    /// and the end of the topic's list say so.
    static let defaultMessagesPerTopic = 10_000

    /// The cutoff for one subscription's messages: its override when it has
    /// one, otherwise the app-wide setting. Nil means keep everything.
    func messageCutoff(overrideDays: Int?, now: Date) -> Date? {
        let retention = overrideDays.map(MessageRetention.init(storedDays:)) ?? messages
        return retention.cutoff(from: now)
    }

    /// The cutoff for downloaded files, for every subscription. It ignores a
    /// topic's override: a topic kept forever still sheds big files on the
    /// attachment schedule, which is what the separate setting is for.
    func attachmentCutoff(now: Date) -> Date? {
        attachments.days.map { now.addingTimeInterval(-Double($0) * 86_400) }
    }

    /// Whether a message's attachment is past its retention, so it shouldn't
    /// be downloaded by itself again. Without this, the queue would fetch a
    /// pruned file straight back while the server still has it.
    func attachmentHasAgedOut(messageTime: Date, isRead: Bool, now: Date) -> Bool {
        guard let cutoff = attachmentCutoff(now: now) else { return false }
        if keepsUnread && !isRead { return false }
        return messageTime < cutoff
    }
}
