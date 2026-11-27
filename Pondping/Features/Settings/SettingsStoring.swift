//
//  SettingsStoring.swift
//  Pondping
//

import Foundation

/// Key-value persistence for user settings. Copied from Pondscroll (#5).
///
/// A protocol rather than `UserDefaults` (or `@AppStorage`) directly, so a unit
/// test can hold values in memory and a UI-test run can be pointed at a scratch
/// suite. The unit tests run inside the app host, which shares one defaults
/// domain with every launch of the app, and `@AppStorage` in a view can't be
/// redirected. Pondscroll dropped iCloud mirroring behind this seam. Pondping
/// has no iCloud sync at all, by decision (#20), so there's only the one
/// conformance.
nonisolated protocol SettingsStoring: Sendable {
    /// Nil when the key has never been written, which is distinct from a
    /// stored zero or false.
    func double(forKey key: String) -> Double?
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool?
    func setDouble(_ value: Double?, forKey key: String)
    func setString(_ value: String?, forKey key: String)
    func setBool(_ value: Bool?, forKey key: String)
}

/// `@unchecked` because `UserDefaults` isn't marked `Sendable`, though it's
/// documented thread-safe.
nonisolated struct UserDefaultsSettingsStore: SettingsStoring, @unchecked Sendable {

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func double(forKey key: String) -> Double? {
        defaults.object(forKey: key) as? Double
    }

    func string(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    func bool(forKey key: String) -> Bool? {
        defaults.object(forKey: key) as? Bool
    }

    func setDouble(_ value: Double?, forKey key: String) {
        set(value, forKey: key)
    }

    func setString(_ value: String?, forKey key: String) {
        set(value, forKey: key)
    }

    func setBool(_ value: Bool?, forKey key: String) {
        set(value, forKey: key)
    }

    private func set(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
