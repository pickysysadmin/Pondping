//
//  PriorityInbox.swift
//  Pondping
//

import Foundation

/// One of ntfy's five priorities as an optional inbox under Unread (#41).
///
/// **ntfy's own names.** No inbox is called "Critical": in Pondping that word
/// means Critical Alerts (#15), which a reader opts into per topic and which
/// keep promises made to Apple (`docs/notes/13-critical-alerts.md`). An inbox
/// of every priority-5 message called Critical would blur the two.
///
/// `allCases` runs from Urgent down, the order the sidebar lists them in.
nonisolated enum PriorityInbox: Int, CaseIterable, Identifiable, Sendable {
    case urgent = 5
    case high = 4
    case `default` = 3
    case low = 2
    case min = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .urgent: "Urgent"
        case .high: "High"
        case .default: "Default"
        case .low: "Low"
        case .min: "Min"
        }
    }

    /// The sidebar's icon. 1, 2, 4 and 5 are `PriorityBadge`'s, so the inbox
    /// and its messages look alike. A message at 3 has no badge, but a sidebar
    /// row with no icon would sit out of line with the others.
    var symbol: String {
        switch self {
        case .urgent: "exclamationmark.2"
        case .high: "exclamationmark"
        case .default: "minus"
        case .low: "arrow.down"
        case .min: "arrow.down.to.line"
        }
    }

    var scope: MessageScope { .priority(rawValue) }

    /// The stored form of a set of inboxes: their priorities, comma-separated.
    nonisolated static func string(from inboxes: Set<PriorityInbox>) -> String {
        allCases.filter(inboxes.contains).map { String($0.rawValue) }.joined(separator: ",")
    }

    /// Anything unrecognised is skipped rather than failing the whole set.
    nonisolated static func inboxes(from string: String) -> Set<PriorityInbox> {
        Set(string.split(separator: ",").compactMap { Int($0).flatMap(PriorityInbox.init(rawValue:)) })
    }
}
