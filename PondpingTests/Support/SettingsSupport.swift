//
//  SettingsSupport.swift
//  PondpingTests
//

import Foundation
@testable import Pondping

/// A `SettingsStoring` that keeps values in memory. Copied from Pondscroll (#5).
///
/// The unit tests run inside the app host, which shares one `UserDefaults`
/// domain with everything else that has ever run there, so a suite that wrote
/// the real defaults would leak a sort order into the next launch of the app.
/// Locked rather than an actor because the tests read it synchronously.
nonisolated final class InMemorySettingsStore: SettingsStoring, @unchecked Sendable {

    private let lock = NSLock()
    private var doubles: [String: Double] = [:]
    private var strings: [String: String] = [:]
    private var bools: [String: Bool] = [:]

    init(
        doubles: [String: Double] = [:],
        strings: [String: String] = [:],
        bools: [String: Bool] = [:]
    ) {
        self.doubles = doubles
        self.strings = strings
        self.bools = bools
    }

    func double(forKey key: String) -> Double? {
        lock.withLock { doubles[key] }
    }

    func string(forKey key: String) -> String? {
        lock.withLock { strings[key] }
    }

    func bool(forKey key: String) -> Bool? {
        lock.withLock { bools[key] }
    }

    func setDouble(_ value: Double?, forKey key: String) {
        lock.withLock { doubles[key] = value }
    }

    func setString(_ value: String?, forKey key: String) {
        lock.withLock { strings[key] = value }
    }

    func setBool(_ value: Bool?, forKey key: String) {
        lock.withLock { bools[key] = value }
    }
}
