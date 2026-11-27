//
//  MessagePreferences.swift
//  Pondping
//

import Foundation
import Observation

/// Which end of a topic Pane 2 starts from (#8).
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

/// Pane 2's display options. Stored through `SettingsStoring` for the same
/// reason as `SidebarPreferences`: `@AppStorage` can't be pointed at the
/// UI-test scratch suite. #9 can fold this into a single settings owner.
@MainActor
@Observable
final class MessagePreferences {

    private enum Key {
        static let order = "ca.pickysysadmin.Pondping.messages.order"
    }

    var order: MessageOrder {
        didSet { storage.setString(order.rawValue, forKey: Key.order) }
    }

    private let storage: any SettingsStoring

    init(storage: any SettingsStoring) {
        self.storage = storage
        self.order = storage.string(forKey: Key.order).flatMap(MessageOrder.init(rawValue:)) ?? .newestFirst
    }
}
