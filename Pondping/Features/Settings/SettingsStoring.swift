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

/// Reads only the values saved in its own domain (#107, X-42a8686748).
/// `UserDefaults` answers from a search list, where a launch argument
/// (`-key value`) comes before the saved value, and the account's global domain
/// (`defaults write -g`) answers for a key that was never saved. On the Mac another
/// app can use them, which was enough to point the push registration at
/// another relay or have the launch prune delete history. Removing the argument
/// domain (`removeVolatileDomain(forName:)`) doesn't work: the arguments still
/// win afterwards, so reads go to CFPreferences, which takes the exact domain.
///
/// Made from a suite's name and not a `UserDefaults`, which can't say which
/// domain it writes.
///
/// `@unchecked` because `UserDefaults` isn't marked `Sendable`, though it's
/// documented thread-safe.
nonisolated struct UserDefaultsSettingsStore: SettingsStoring, @unchecked Sendable {

    private let defaults: UserDefaults
    /// Nil for the app's own domain.
    private let suiteName: String?

    /// The app's own domain, `UserDefaults.standard`.
    init() {
        defaults = .standard
        suiteName = nil
    }

    /// A suite, such as the App Group's. Nil when it won't open.
    init?(suiteName: String) {
        guard let suite = UserDefaults(suiteName: suiteName) else { return nil }
        defaults = suite
        self.suiteName = suiteName
    }

    func double(forKey key: String) -> Double? {
        saved(key) as? Double
    }

    func string(forKey key: String) -> String? {
        saved(key) as? String
    }

    func bool(forKey key: String) -> Bool? {
        saved(key) as? Bool
    }

    /// The domain `UserDefaults.set` writes to: this user, any host.
    private func saved(_ key: String) -> Any? {
        CFPreferencesCopyValue(
            key as CFString,
            suiteName.map { $0 as CFString } ?? kCFPreferencesCurrentApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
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

/// Reads another store and drops every write. For a launch whose store didn't
/// open (#127, X-2a73824d0e): its empty stand-in has no topics, and what was
/// saved about the real ones would be rewritten or dropped to match.
nonisolated struct ReadOnlySettingsStore: SettingsStoring {

    private let storage: any SettingsStoring

    init(_ storage: any SettingsStoring) {
        self.storage = storage
    }

    func double(forKey key: String) -> Double? { storage.double(forKey: key) }
    func string(forKey key: String) -> String? { storage.string(forKey: key) }
    func bool(forKey key: String) -> Bool? { storage.bool(forKey: key) }
    func setDouble(_ value: Double?, forKey key: String) {}
    func setString(_ value: String?, forKey key: String) {}
    func setBool(_ value: Bool?, forKey key: String) {}
}
