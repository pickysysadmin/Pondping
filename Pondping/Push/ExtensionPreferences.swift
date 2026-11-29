//
//  ExtensionPreferences.swift
//  Pondping
//

import Foundation

/// The settings the Notification Service Extension needs, mirrored into the
/// App Group's `UserDefaults` suite (#12).
///
/// `AppSettings` keeps `.standard`, which belongs to the app's own container,
/// so the extension can't read it. Rather than move every key (and migrate
/// them), the app writes a copy of the few the extension uses, at launch and
/// on every change, and `AppSettings` stays the one owner. The copy uses the
/// same keys, so a reader of the suite sees what Settings shows.
///
/// Today that's the attachment policy and size cap (#10): an image the reader
/// has said not to download by itself mustn't be fetched by the extension
/// either.
nonisolated struct ExtensionPreferences: Sendable {

    /// `AppSettings.Key`'s strings, repeated rather than referenced so the
    /// extension doesn't compile `AppSettings` and the SwiftUI it brings.
    /// `ExtensionPreferencesTests` pins them to each other.
    enum Key {
        static let attachmentPolicy = "ca.pickysysadmin.Pondping.attachments.policy"
        static let attachmentSizeLimit = "ca.pickysysadmin.Pondping.attachments.sizeLimit"
        /// The push health check's topic hash while a check runs (#13).
        static let pushCheckPending = "ca.pickysysadmin.Pondping.pushCheck.pending"
        /// The hash of the last check push the extension saw.
        static let pushCheckArrived = "ca.pickysysadmin.Pondping.pushCheck.arrived"
    }

    private let storage: any SettingsStoring

    init(storage: any SettingsStoring) {
        self.storage = storage
    }

    /// The App Group suite, or nil when the entitlement is missing.
    static func appGroup() -> ExtensionPreferences? {
        UserDefaults(suiteName: PondpingSchema.appGroupIdentifier)
            .map { ExtensionPreferences(storage: UserDefaultsSettingsStore(defaults: $0)) }
    }

    var attachmentPreferences: AttachmentPreferences {
        var preferences = AttachmentPreferences()
        if let policy = storage.string(forKey: Key.attachmentPolicy).flatMap(AttachmentDownloadPolicy.init(rawValue:)) {
            preferences.policy = policy
        }
        if let limit = storage.string(forKey: Key.attachmentSizeLimit).flatMap(AttachmentSizeLimit.init(rawValue:)) {
            preferences.sizeLimit = limit
        }
        return preferences
    }

    func write(_ preferences: AttachmentPreferences) {
        storage.setString(preferences.policy.rawValue, forKey: Key.attachmentPolicy)
        storage.setString(preferences.sizeLimit.rawValue, forKey: Key.attachmentSizeLimit)
    }

    // MARK: - Push health check (#13)

    /// The app writes the check's hash here while a check runs, so the
    /// extension can tell the check's push from a stray one. The app sees the
    /// push itself while it's in front (`NotificationRouter`); this covers the
    /// reader locking the phone mid-check, when only the extension sees it.
    var pendingPushCheckHash: String? {
        storage.string(forKey: Key.pushCheckPending)
    }

    func setPendingPushCheckHash(_ hash: String?) {
        storage.setString(hash, forKey: Key.pushCheckPending)
        if hash != nil { storage.setString(nil, forKey: Key.pushCheckArrived) }
    }

    var arrivedPushCheckHash: String? {
        storage.string(forKey: Key.pushCheckArrived)
    }

    func recordPushCheckArrival(_ hash: String) {
        storage.setString(hash, forKey: Key.pushCheckArrived)
    }
}
