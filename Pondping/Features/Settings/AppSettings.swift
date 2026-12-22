//
//  AppSettings.swift
//  Pondping
//

import SwiftUI

// MARK: - Appearance

/// The three-way theme picker in Settings (#9). Copied from Pondscroll.
///
/// Applied with one `preferredColorScheme` per window (`PondpingApp`). Nothing
/// that draws a message reads it: the palette's colours follow
/// `\.colorScheme`, so they come along on their own.
nonisolated enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Nil means "follow the system", which is what `preferredColorScheme`
    /// wants for the automatic case.
    var colorScheme: ColorScheme? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

// MARK: - Settings

/// Every persisted user setting (#9). Adapted from Pondscroll's `AppSettings`.
///
/// **One owner instead of two.** #5's `SidebarPreferences` and #8's
/// `MessagePreferences` were folded in here, as Pondscroll did, keeping their
/// keys, so a development install keeps its sort, hide-read and order.
///
/// **Local only.** There's no iCloud mirror, by decision (#20), so Pondscroll's
/// `CloudSettingsSyncing` and its key lists didn't come across. Credentials
/// live in the Keychain (`NtfyCredentialStore`) and never pass through here.
///
/// **The list and the message body have separate type settings.** A dense list
/// of headlines and a long message are read at different sizes, and changing
/// one mustn't move the other (Pondscroll's list and reader). The list's pair
/// is set from Pane 2's bar, and the body's from the detail's toolbar. Both
/// are in Settings, under Appearance.
@MainActor
@Observable
final class AppSettings {

    /// Body size, the base `ListTypography`'s offsets are measured from.
    nonisolated static let defaultFontSize: Double = 17
    /// Small enough to be dense, large enough to be an accessibility setting in
    /// its own right. Dynamic Type multiplies whatever is chosen here
    /// (`ListTypography.dynamicTypeSize`), so the range is before scaling.
    nonisolated static let fontSizeRange: ClosedRange<Double> = 12...28
    nonisolated static let fontSizeStep: Double = 1

    nonisolated enum Key {
        static let listFontSize = "ca.pickysysadmin.Pondping.list.fontSize"
        static let listFontFamily = "ca.pickysysadmin.Pondping.list.fontFamily"
        static let bodyFontSize = "ca.pickysysadmin.Pondping.body.fontSize"
        static let bodyFontFamily = "ca.pickysysadmin.Pondping.body.fontFamily"
        static let theme = "ca.pickysysadmin.Pondping.appearance.theme"
        // The next three are #5's and #8's keys, unchanged.
        static let sidebarSort = "ca.pickysysadmin.Pondping.sidebar.sort"
        static let hidesRead = "ca.pickysysadmin.Pondping.sidebar.hidesRead"
        static let priorityInboxes = "ca.pickysysadmin.Pondping.sidebar.priorityInboxes"
        static let priorityInboxesIncludeMuted = "ca.pickysysadmin.Pondping.sidebar.priorityInboxesIncludeMuted"
        static let messageOrder = "ca.pickysysadmin.Pondping.messages.order"
        static let marksReadOnOpen = "ca.pickysysadmin.Pondping.reading.marksReadOnOpen"
        static let rendersMarkdown = "ca.pickysysadmin.Pondping.reading.rendersMarkdown"
        static let syncsReadState = "ca.pickysysadmin.Pondping.reading.syncsReadState"
        static let syncsDeletes = "ca.pickysysadmin.Pondping.reading.syncsDeletes"
        static let attachmentPolicy = "ca.pickysysadmin.Pondping.attachments.policy"
        static let attachmentSizeLimit = "ca.pickysysadmin.Pondping.attachments.sizeLimit"
        static let messageRetention = "ca.pickysysadmin.Pondping.retention.messages"
        static let attachmentRetention = "ca.pickysysadmin.Pondping.retention.attachments"
        static let keepsUnread = "ca.pickysysadmin.Pondping.retention.keepsUnread"
        static let relayURL = "ca.pickysysadmin.Pondping.push.relayURL"
        static let showsMenuBarExtra = "ca.pickysysadmin.Pondping.mac.showsMenuBarExtra"
    }

    private let storage: any SettingsStoring
    /// The App Group copy the Notification Service Extension reads (#12).
    /// Nil for a test, which mustn't write the shared suite.
    private let extensionPreferences: ExtensionPreferences?

    // MARK: List typography (Pane 2)

    /// Clamped on write, so a stored value from a build with a wider range, or
    /// a caller that steps past the end, can't produce unreadable text. The
    /// re-entrant assignment runs `didSet` again and stores the clamped value.
    var listFontSize: Double = AppSettings.defaultFontSize {
        didSet {
            let clamped = Self.clamp(listFontSize)
            guard clamped == listFontSize else {
                listFontSize = clamped
                return
            }
            storage.setDouble(listFontSize, forKey: Key.listFontSize)
        }
    }

    var listFontFamily: AppFontFamily = .system {
        didSet { storage.setString(listFontFamily.rawValue, forKey: Key.listFontFamily) }
    }

    /// What Pane 2 builds its fonts from. The view fills in the Dynamic Type
    /// scale, because this object has no environment to read it from.
    var listTypography: ListTypography {
        ListTypography(fontSize: listFontSize, family: listFontFamily)
    }

    var canIncreaseListFontSize: Bool { listFontSize < Self.fontSizeRange.upperBound }
    var canDecreaseListFontSize: Bool { listFontSize > Self.fontSizeRange.lowerBound }
    var isListTypographyDefault: Bool {
        listFontSize == Self.defaultFontSize && listFontFamily == .system
    }

    func increaseListFontSize() { listFontSize += Self.fontSizeStep }
    func decreaseListFontSize() { listFontSize -= Self.fontSizeStep }

    func resetListTypography() {
        listFontSize = Self.defaultFontSize
        listFontFamily = .system
    }

    // MARK: Body typography (the detail)

    /// The detail's size and family. Same range, step and clamping as the
    /// list's: two settings, one scale.
    var bodyFontSize: Double = AppSettings.defaultFontSize {
        didSet {
            let clamped = Self.clamp(bodyFontSize)
            guard clamped == bodyFontSize else {
                bodyFontSize = clamped
                return
            }
            storage.setDouble(bodyFontSize, forKey: Key.bodyFontSize)
        }
    }

    var bodyFontFamily: AppFontFamily = .system {
        didSet { storage.setString(bodyFontFamily.rawValue, forKey: Key.bodyFontFamily) }
    }

    /// What the detail builds its fonts from: the same roles as the list's,
    /// from the body's own pair. The detail's header (topic, time, tags) is
    /// part of reading the message, so it follows the body too.
    var bodyTypography: ListTypography {
        ListTypography(fontSize: bodyFontSize, family: bodyFontFamily)
    }

    var canIncreaseBodyFontSize: Bool { bodyFontSize < Self.fontSizeRange.upperBound }
    var canDecreaseBodyFontSize: Bool { bodyFontSize > Self.fontSizeRange.lowerBound }
    var isBodyTypographyDefault: Bool {
        bodyFontSize == Self.defaultFontSize && bodyFontFamily == .system
    }

    func increaseBodyFontSize() { bodyFontSize += Self.fontSizeStep }
    func decreaseBodyFontSize() { bodyFontSize -= Self.fontSizeStep }

    func resetBodyTypography() {
        bodyFontSize = Self.defaultFontSize
        bodyFontFamily = .system
    }

    // MARK: Appearance

    var theme: AppTheme = .automatic {
        didSet { storage.setString(theme.rawValue, forKey: Key.theme) }
    }

    // MARK: Sidebar (#5)

    var sidebarSort: SidebarSort = .recentActivity {
        didSet { storage.setString(sidebarSort.rawValue, forKey: Key.sidebarSort) }
    }

    /// Off by default, so a fresh install shows every topic it subscribed to.
    var hidesReadTopics = false {
        didSet { storage.setBool(hidesReadTopics, forKey: Key.hidesRead) }
    }

    // MARK: Priority inboxes (#41)

    /// The priority inboxes shown under Unread. Five toggles and no master
    /// switch: the feature is off when the set is empty, which it is by
    /// default, so a fresh install's sidebar is unchanged.
    var priorityInboxes: Set<PriorityInbox> = [] {
        didSet { storage.setString(PriorityInbox.string(from: priorityInboxes), forKey: Key.priorityInboxes) }
    }

    /// The enabled inboxes in sidebar order, Urgent first.
    var enabledPriorityInboxes: [PriorityInbox] {
        PriorityInbox.allCases.filter(priorityInboxes.contains)
    }

    func isPriorityInboxEnabled(_ inbox: PriorityInbox) -> Bool {
        priorityInboxes.contains(inbox)
    }

    func setPriorityInbox(_ inbox: PriorityInbox, enabled: Bool) {
        if enabled {
            priorityInboxes.insert(inbox)
        } else {
            priorityInboxes.remove(inbox)
        }
    }

    /// Off by default: a muted topic's Urgent messages turning up in the
    /// Urgent inbox would undo the mute (#41). Unread still counts them,
    /// whatever this says, as it did before.
    var priorityInboxesIncludeMuted = false {
        didSet { storage.setBool(priorityInboxesIncludeMuted, forKey: Key.priorityInboxesIncludeMuted) }
    }

    // MARK: Reading

    /// Which end of a topic Pane 2 starts from (#8).
    var messageOrder: MessageOrder = .newestFirst {
        didSet { storage.setString(messageOrder.rawValue, forKey: Key.messageOrder) }
    }

    /// Whether opening a message marks it read. On by default, as in #7.
    ///
    /// Off, a message stays unread until the detail's toggle, a swipe or
    /// mark-all says otherwise, for someone who wants the unread view as a
    /// to-do list. **The last-read marker moves on open either way**: it's a
    /// position, not read state (#8), and the divider has to follow the
    /// reader whatever this says.
    var marksReadOnOpen = true {
        didSet { storage.setBool(marksReadOnOpen, forKey: Key.marksReadOnOpen) }
    }

    /// Whether a `text/markdown` body is rendered in the detail. Off, it's
    /// shown as the publisher sent it, with its links still tappable.
    ///
    /// The list's preview is plain text either way: one line of `**` and `#`
    /// says nothing a reader needs. The per-topic "always render markdown"
    /// switch #7 deferred needs a V2 schema and is still deferred.
    var rendersMarkdown = true {
        didSet { storage.setBool(rendersMarkdown, forKey: Key.rendersMarkdown) }
    }

    /// Whether reading a message tells the ntfy server, so the web app and
    /// Pondping on the reader's other devices mark it read too (#28). On by
    /// default: it goes only to the reader's own server, it carries a message
    /// id and nothing else, and it isn't forwarded to the relay
    /// (`OutboxSender.readSync`). Off, the queue of unsent reads is emptied.
    var syncsReadState = true {
        didSet { storage.setBool(syncsReadState, forKey: Key.syncsReadState) }
    }

    /// Whether deleting a message also deletes it on the ntfy server, and so
    /// from the web app and the reader's other devices (#42). **Off by
    /// default**, Eric's call: unlike a read, a delete can't be taken back,
    /// and it reaches every other reader of the topic, not just this one.
    /// Off, a delete stays on this device, and the queue of unsent deletes
    /// is emptied (`OutboxSender.deleteSync`).
    var syncsDeletes = false {
        didSet { storage.setBool(syncsDeletes, forKey: Key.syncsDeletes) }
    }

    // MARK: Storage (#10)

    /// When attachments download by themselves. Always by default: the point
    /// of #10 is that an attachment is still there in the morning, and a
    /// default that waits for Wi-Fi would miss files that expire overnight.
    var attachmentPolicy: AttachmentDownloadPolicy = .always {
        didSet {
            storage.setString(attachmentPolicy.rawValue, forKey: Key.attachmentPolicy)
            extensionPreferences?.write(attachmentPreferences)
        }
    }

    var attachmentSizeLimit: AttachmentSizeLimit = .mb15 {
        didSet {
            storage.setString(attachmentSizeLimit.rawValue, forKey: Key.attachmentSizeLimit)
            extensionPreferences?.write(attachmentPreferences)
        }
    }

    var attachmentPreferences: AttachmentPreferences {
        AttachmentPreferences(policy: attachmentPolicy, sizeLimit: attachmentSizeLimit)
    }

    // MARK: Retention (#11)

    /// The app-wide message retention. A topic's override replaces it.
    ///
    /// Picking a value deletes nothing on the tap. It applies at the next
    /// prune, which `RetentionPruner` runs as soon as Settings closes or the
    /// app comes back to the front (Pondscroll's `applyRetention` rule): a
    /// reader stepping through the menu shouldn't lose messages to a value
    /// they only passed over.
    var messageRetention: MessageRetention = .default {
        didSet { storage.setString(String(messageRetention.rawValue), forKey: Key.messageRetention) }
    }

    var attachmentRetention: AttachmentRetention = .default {
        didSet {
            storage.setString(attachmentRetention.rawValue, forKey: Key.attachmentRetention)
            extensionPreferences?.writeAttachmentRetention(retentionRules)
        }
    }

    /// Unread messages are never pruned while this is on.
    var keepsUnread = true {
        didSet {
            storage.setBool(keepsUnread, forKey: Key.keepsUnread)
            extensionPreferences?.writeAttachmentRetention(retentionRules)
        }
    }

    var retentionRules: RetentionRules {
        RetentionRules(messages: messageRetention, attachments: attachmentRetention, keepsUnread: keepsUnread)
    }

    // MARK: Notifications (#12)

    /// The Pondping relay this device registers with. The production relay
    /// unless someone runs their own (the relay is portable, #20). Stored
    /// only when it differs, so a later change of default reaches everyone
    /// who never touched it. Saving is `PushRegistrar`'s cue to move the
    /// registration, which `SettingsView` triggers.
    var relayURL: URL = RelayClient.defaultURL {
        didSet {
            storage.setString(relayURL == RelayClient.defaultURL ? nil : relayURL.absoluteString, forKey: Key.relayURL)
        }
    }

    var isRelayURLDefault: Bool { relayURL == RelayClient.defaultURL }

    // MARK: Mac (#21)

    /// The menu bar extra: the unread count and the newest messages. Off by
    /// default, because an icon nobody asked for is clutter in a crowded
    /// menu bar. Open at Login isn't here: `LoginItem` reads it from the
    /// system.
    var showsMenuBarExtra = false {
        didSet { storage.setBool(showsMenuBarExtra, forKey: Key.showsMenuBarExtra) }
    }

    // MARK: Lifecycle

    init(storage: any SettingsStoring, extensionPreferences: ExtensionPreferences? = nil) {
        self.storage = storage
        self.extensionPreferences = extensionPreferences
        // Property observers don't run during `init`, so reading stored values
        // here doesn't write them straight back out.
        if let stored = storage.double(forKey: Key.listFontSize) {
            listFontSize = Self.clamp(stored)
        }
        if let family = storage.string(forKey: Key.listFontFamily).flatMap(AppFontFamily.init(rawValue:)) {
            listFontFamily = family
        }
        if let stored = storage.double(forKey: Key.bodyFontSize) {
            bodyFontSize = Self.clamp(stored)
        }
        if let family = storage.string(forKey: Key.bodyFontFamily).flatMap(AppFontFamily.init(rawValue:)) {
            bodyFontFamily = family
        }
        // An unknown raw value, from some later build, leaves the default.
        if let stored = storage.string(forKey: Key.theme).flatMap(AppTheme.init(rawValue:)) {
            theme = stored
        }
        if let stored = storage.string(forKey: Key.sidebarSort).flatMap(SidebarSort.init(rawValue:)) {
            sidebarSort = stored
        }
        if let stored = storage.bool(forKey: Key.hidesRead) {
            hidesReadTopics = stored
        }
        if let stored = storage.string(forKey: Key.priorityInboxes) {
            priorityInboxes = PriorityInbox.inboxes(from: stored)
        }
        if let stored = storage.bool(forKey: Key.priorityInboxesIncludeMuted) {
            priorityInboxesIncludeMuted = stored
        }
        if let stored = storage.string(forKey: Key.messageOrder).flatMap(MessageOrder.init(rawValue:)) {
            messageOrder = stored
        }
        if let stored = storage.bool(forKey: Key.marksReadOnOpen) {
            marksReadOnOpen = stored
        }
        if let stored = storage.bool(forKey: Key.rendersMarkdown) {
            rendersMarkdown = stored
        }
        if let stored = storage.bool(forKey: Key.syncsReadState) {
            syncsReadState = stored
        }
        if let stored = storage.bool(forKey: Key.syncsDeletes) {
            syncsDeletes = stored
        }
        if let stored = storage.string(forKey: Key.attachmentPolicy).flatMap(AttachmentDownloadPolicy.init(rawValue:)) {
            attachmentPolicy = stored
        }
        if let stored = storage.string(forKey: Key.attachmentSizeLimit).flatMap(AttachmentSizeLimit.init(rawValue:)) {
            attachmentSizeLimit = stored
        }
        if let stored = storage.string(forKey: Key.messageRetention).flatMap(Int.init) {
            messageRetention = MessageRetention(storedDays: stored)
        }
        if let stored = storage.string(forKey: Key.attachmentRetention).flatMap(AttachmentRetention.init(rawValue:)) {
            attachmentRetention = stored
        }
        if let stored = storage.bool(forKey: Key.keepsUnread) {
            keepsUnread = stored
        }
        if let stored = storage.string(forKey: Key.relayURL).flatMap(RelayClient.normalizedURL) {
            relayURL = stored
        }
        if let stored = storage.bool(forKey: Key.showsMenuBarExtra) {
            showsMenuBarExtra = stored
        }
        // Once per launch as well as on every change, so the copy also
        // exists for a reader who set the policy before #12 shipped.
        extensionPreferences?.write(attachmentPreferences)
        extensionPreferences?.writeAttachmentRetention(retentionRules)
    }

    nonisolated private static func clamp(_ size: Double) -> Double {
        min(max(size, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }
}
