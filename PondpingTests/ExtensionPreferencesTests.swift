//
//  ExtensionPreferencesTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The App Group copy of the settings the extension reads (#12).
@Suite("Extension preferences")
@MainActor
struct ExtensionPreferencesTests {

    @Test("The mirror uses the same keys as Settings")
    func keysMatch() {
        #expect(ExtensionPreferences.Key.attachmentPolicy == AppSettings.Key.attachmentPolicy)
        #expect(ExtensionPreferences.Key.attachmentSizeLimit == AppSettings.Key.attachmentSizeLimit)
        #expect(ExtensionPreferences.Key.attachmentRetention == AppSettings.Key.attachmentRetention)
        #expect(ExtensionPreferences.Key.keepsUnread == AppSettings.Key.keepsUnread)
    }

    @Test("Settings writes the attachment policy to the mirror at launch and on every change")
    func mirrors() {
        let shared = InMemorySettingsStore()
        let mirror = ExtensionPreferences(storage: shared)
        let settings = AppSettings(storage: InMemorySettingsStore(), extensionPreferences: mirror)
        #expect(mirror.attachmentPreferences == AttachmentPreferences())
        #expect(shared.string(forKey: ExtensionPreferences.Key.attachmentPolicy) == "always")

        settings.attachmentPolicy = .wifiOnly
        settings.attachmentSizeLimit = .mb50
        #expect(mirror.attachmentPreferences == AttachmentPreferences(policy: .wifiOnly, sizeLimit: .mb50))
    }

    @Test("X-87651d28a7: Settings writes attachment retention to the mirror at launch and on every change (#101)")
    func x_87651d28a7_mirrorsRetention() {
        let mirror = ExtensionPreferences(storage: InMemorySettingsStore())
        #expect(mirror.attachmentRetentionRules == RetentionRules(), "an app that hasn't launched since the update")
        let stored = InMemorySettingsStore()
        AppSettings(storage: stored).attachmentRetention = .oneWeek

        let settings = AppSettings(storage: stored, extensionPreferences: mirror)
        #expect(mirror.attachmentRetentionRules == RetentionRules(attachments: .oneWeek, keepsUnread: true))

        settings.attachmentRetention = .oneDay
        settings.keepsUnread = false
        #expect(mirror.attachmentRetentionRules == RetentionRules(attachments: .oneDay, keepsUnread: false))
    }

    @Test("The relay URL is stored only when it isn't the default")
    func relayURL() {
        let storage = InMemorySettingsStore()
        let settings = AppSettings(storage: storage)
        #expect(settings.relayURL == RelayClient.defaultURL)

        settings.relayURL = URL(string: "https://own-relay.example.org")!
        #expect(storage.string(forKey: AppSettings.Key.relayURL) == "https://own-relay.example.org")
        #expect(AppSettings(storage: storage).relayURL.absoluteString == "https://own-relay.example.org")

        settings.relayURL = RelayClient.defaultURL
        #expect(storage.string(forKey: AppSettings.Key.relayURL) == nil)
    }
}
