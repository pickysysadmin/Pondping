//
//  SettingsStoreTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Settings come from where they were saved, and nowhere else (#107,
/// X-42a8686748). The argument domain is set from inside the process, which
/// `UserDefaults` treats like real launch arguments: each test checks that it
/// does, or it would pass without proving anything.
@Suite("Settings store", .serialized)
struct SettingsStoreTests {

    private static let suite = "ca.pickysysadmin.Pondping.settingsStoreTests"

    /// Runs `body` as if the app had been launched with `arguments`.
    private func launched<T>(with arguments: [String: Any], _ body: () throws -> T) rethrows -> T {
        let defaults = UserDefaults.standard
        let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(
            original.merging(arguments) { $1 }, forName: UserDefaults.argumentDomain
        )
        defer { defaults.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
        return try body()
    }

    // THREAT-MODEL I29
    @Test("X-42a8686748: launch arguments don't set the relay or retention")
    func X_42a8686748_argumentsDoNotReachSettings() throws {
        let storage = try #require(UserDefaultsSettingsStore(suiteName: Self.suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.suite) }
        let expected = AppSettings(storage: InMemorySettingsStore())
        let arguments: [String: Any] = [
            AppSettings.Key.relayURL: "https://relay.attacker.example",
            AppSettings.Key.messageRetention: "1",
            AppSettings.Key.keepsUnread: !expected.keepsUnread,
        ]
        try launched(with: arguments) {
            let searched = try #require(UserDefaults(suiteName: Self.suite))
            #expect(searched.string(forKey: AppSettings.Key.relayURL) == "https://relay.attacker.example")

            let settings = AppSettings(storage: storage)
            #expect(settings.relayURL == expected.relayURL)
            #expect(settings.messageRetention == expected.messageRetention)
            #expect(settings.keepsUnread == expected.keepsUnread)
        }
    }

    /// The app's own domain, which a normal launch reads.
    // THREAT-MODEL I29
    @Test("X-42a8686748: a saved value wins over an argument in the app's own domain")
    func X_42a8686748_standardDomain() {
        let key = "ca.pickysysadmin.Pondping.tests.\(UUID())"
        let storage = UserDefaultsSettingsStore()
        defer { storage.setString(nil, forKey: key) }
        launched(with: [key: "argument"]) {
            #expect(UserDefaults.standard.string(forKey: key) == "argument")
            #expect(storage.string(forKey: key) == nil)
            storage.setString("saved", forKey: key)
            #expect(storage.string(forKey: key) == "saved")
        }
    }

    /// The critical-alert opt-ins and the alert record live in the App Group's
    /// suite, so an exact-domain read has to work there too: if it didn't, no
    /// alert would ever be critical. A key of its own, removed afterwards.
    // THREAT-MODEL I29
    @Test("X-42a8686748: the App Group suite reads its own values, not arguments")
    func X_42a8686748_appGroup() throws {
        let key = "ca.pickysysadmin.Pondping.tests.\(UUID())"
        let storage = try #require(UserDefaultsSettingsStore(suiteName: PondpingSchema.appGroupIdentifier))
        defer { storage.setString(nil, forKey: key) }
        launched(with: [key: "argument"]) {
            #expect(storage.string(forKey: key) == nil)
            storage.setString("saved", forKey: key)
            #expect(storage.string(forKey: key) == "saved")
        }
    }

    @Test("Each type reads back as it was saved, and nil removes it")
    func roundTrip() throws {
        let storage = try #require(UserDefaultsSettingsStore(suiteName: Self.suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: Self.suite) }
        storage.setString("text", forKey: "string")
        storage.setDouble(17.5, forKey: "double")
        storage.setBool(false, forKey: "bool")
        #expect(storage.string(forKey: "string") == "text")
        #expect(storage.double(forKey: "double") == 17.5)
        #expect(storage.bool(forKey: "bool") == false)
        storage.setBool(nil, forKey: "bool")
        #expect(storage.bool(forKey: "bool") == nil)
    }
}
