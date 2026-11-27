//
//  SidebarPreferences.swift
//  Pondping
//

import Foundation
import Observation

/// Pane 1's two display options: the sort, and whether to hide topics with
/// nothing unread (ntfy-ios PR 60, #5).
///
/// The issue asked for `@AppStorage`. These land in the same `UserDefaults`,
/// but through `SettingsStoring`, because `@AppStorage` in a view can't be
/// pointed at the UI-test scratch suite, so a test that flipped the sort would
/// leave it flipped on the developer's own launches. #9 can fold these into a
/// single settings owner, as Pondscroll's `AppSettings` did.
@MainActor
@Observable
final class SidebarPreferences {

    private enum Key {
        static let sort = "ca.pickysysadmin.Pondping.sidebar.sort"
        static let hidesRead = "ca.pickysysadmin.Pondping.sidebar.hidesRead"
    }

    var sort: SidebarSort {
        didSet { storage.setString(sort.rawValue, forKey: Key.sort) }
    }

    /// Off by default, so a fresh install shows every topic it subscribed to.
    var hidesRead: Bool {
        didSet { storage.setBool(hidesRead, forKey: Key.hidesRead) }
    }

    private let storage: any SettingsStoring

    init(storage: any SettingsStoring) {
        self.storage = storage
        self.sort = storage.string(forKey: Key.sort).flatMap(SidebarSort.init(rawValue:)) ?? .recentActivity
        self.hidesRead = storage.bool(forKey: Key.hidesRead) ?? false
    }
}
