//
//  MessageOrder.swift
//  Pondping
//

import Foundation

/// Which end of a topic Pane 2 starts from (#8). Stored by `AppSettings`
/// (#9), and set in Settings, under Reading.
nonisolated enum MessageOrder: String, CaseIterable, Sendable {
    /// The default, as ntfy's own apps and Pondscroll show a list.
    case newestFirst
    /// Chronological, for reading a topic top to bottom like a thread.
    case oldestFirst

    var title: String {
        switch self {
        case .newestFirst: "Newest First"
        case .oldestFirst: "Oldest First"
        }
    }
}
