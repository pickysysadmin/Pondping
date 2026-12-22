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
/// That's the attachment policy and size cap (#10), and how long attachments
/// are kept (#101): a file the reader has said not to download by itself, or
/// not to keep this long, mustn't be fetched by the extension either.
nonisolated struct ExtensionPreferences: Sendable {

    /// `AppSettings.Key`'s strings, repeated rather than referenced so the
    /// extension doesn't compile `AppSettings` and the SwiftUI it brings.
    /// `ExtensionPreferencesTests` pins them to each other.
    enum Key {
        static let attachmentPolicy = "ca.pickysysadmin.Pondping.attachments.policy"
        static let attachmentSizeLimit = "ca.pickysysadmin.Pondping.attachments.sizeLimit"
        static let attachmentRetention = "ca.pickysysadmin.Pondping.retention.attachments"
        static let keepsUnread = "ca.pickysysadmin.Pondping.retention.keepsUnread"
        /// The push health check's topic hash while a check runs (#13).
        static let pushCheckPending = "ca.pickysysadmin.Pondping.pushCheck.pending"
        /// The hash of the last check push the extension saw.
        static let pushCheckArrived = "ca.pickysysadmin.Pondping.pushCheck.arrived"
        /// The topics opted in to critical alerts (#15), as comma-separated
        /// `Subscription.id`s. Owned here, not mirrored: it's per topic, and
        /// the extension is its main reader.
        static let criticalAlertTopics = "ca.pickysysadmin.Pondping.criticalAlerts.topics"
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

    /// The attachment half of the reader's retention (#101). The message half
    /// stays at its defaults: the extension never prunes. Without a mirrored
    /// value, files are kept as long as their messages, as in `AppSettings`.
    var attachmentRetentionRules: RetentionRules {
        var rules = RetentionRules()
        if let kept = storage.string(forKey: Key.attachmentRetention).flatMap(AttachmentRetention.init(rawValue:)) {
            rules.attachments = kept
        }
        if let keepsUnread = storage.bool(forKey: Key.keepsUnread) { rules.keepsUnread = keepsUnread }
        return rules
    }

    func writeAttachmentRetention(_ rules: RetentionRules) {
        storage.setString(rules.attachments.rawValue, forKey: Key.attachmentRetention)
        storage.setBool(rules.keepsUnread, forKey: Key.keepsUnread)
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

    // MARK: - Critical alerts (#15)

    /// The topics whose priority-5 messages may be critical alerts. Kept here
    /// rather than as a `Subscription` column so it needs no V2 schema, and so
    /// the safe state is the empty one: a missing key, a key this build can't
    /// parse, or a suite that won't open all read as "no topics", never as
    /// "all topics". An unsubscribed topic's id is harmless (ids aren't
    /// reused) and `retainCriticalAlertTopics` drops it.
    var criticalAlertTopics: Set<UUID> {
        guard let raw = storage.string(forKey: Key.criticalAlertTopics) else { return [] }
        return Set(raw.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }

    /// Only ever called for one topic, from the reader's own tap. There is
    /// deliberately no "all topics" form.
    func setCriticalAlerts(_ isOn: Bool, subscriptionID: UUID) {
        var topics = criticalAlertTopics
        if isOn {
            topics.insert(subscriptionID)
        } else {
            topics.remove(subscriptionID)
        }
        write(criticalAlertTopics: topics)
    }

    /// Forgets topics that are no longer subscribed. It can only remove.
    func retainCriticalAlertTopics(_ subscriptionIDs: Set<UUID>) {
        let topics = criticalAlertTopics
        let kept = topics.intersection(subscriptionIDs)
        if kept != topics { write(criticalAlertTopics: kept) }
    }

    private func write(criticalAlertTopics topics: Set<UUID>) {
        let raw = topics.map(\.uuidString).sorted().joined(separator: ",")
        storage.setString(raw.isEmpty ? nil : raw, forKey: Key.criticalAlertTopics)
    }
}
