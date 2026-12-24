//
//  RelayRecords.swift
//  Pondping
//

import Foundation

/// What one relay may hold about this device, saved (#125).
///
/// **Why one record.** This used to be seven values in `PushRegistrar`, some
/// saved and some not, and every relay move had to update several of them
/// correctly. Three audits in a row found a move or a relaunch that didn't (#85,
/// #102, #125). Now there's one record per relay, and `PushRegistrar` compares
/// it with what's wanted and sends the difference: the relay in use should
/// hold the current token and topics, and every other relay nothing.
nonisolated struct RelayRecord: Codable, Equatable, Sendable {

    /// The last registration the relay accepted.
    struct Accepted: Codable, Equatable, Sendable {
        /// Nil when it was accepted by a build from before #125, which saved
        /// only the time.
        var token: String?
        /// Nil when it isn't known which topics the relay holds.
        var hashes: [String]?
        var at: Date
    }

    let url: URL
    /// Every token the relay may hold, newest last. One is added before its
    /// `PUT` goes out, because the answer may be lost after the relay applied
    /// it, or the process may end first (#102). So a `DELETE` names only
    /// tokens this relay was sent (F-2e741c7bba).
    var tokens: [String] = []
    /// Only for the relay in use. Moving back to a relay always sends, so
    /// nothing would ever be compared with an old relay's.
    var accepted: Accepted?
    /// What the relay holds isn't known, and a `PUT` settles it: one went out
    /// that it neither accepted nor called a bug (#102, X-fb25c491d4), or the
    /// reader moved back to it. Saved, so that a
    /// background launch sends it again: before #125 a topic's removal that
    /// failed was forgotten with the process (X-cc14b005d3).
    var isSendOwed = false
    /// No request to this relay before then: the end of an `over_capacity`
    /// wait (#37), or of the wait after a failed `DELETE` (#85). Saved for
    /// background launches. A launch that gets a token starts afresh.
    var notBefore: Date?
    /// When the reader moved to another relay. Nil for the relay in use.
    var leftAt: Date?
    /// When this record was first seen past the relay's expiry. See
    /// `RelayRecords.settle`.
    var expiredSeenAt: Date?

    func isFor(_ other: URL) -> Bool { url.isSameRelay(as: other) }

    /// The relay accepted the last registration it was sent.
    var isSettled: Bool { accepted != nil && !isSendOwed }

    /// No wait is longer than a day, so a date further off means the clock was
    /// moved back, and counts as over.
    func isWaiting(at now: Date) -> Bool {
        guard let notBefore else { return false }
        return now < notBefore && notBefore.timeIntervalSince(now) <= PushRegistrar.maxCapacityWait
    }

    /// Whether the last success is too old to rely on, or from the future,
    /// which is a clock that was moved back: waiting for it to come round
    /// could outlast the relay's 60 days.
    func isStale(at now: Date) -> Bool {
        guard let accepted else { return true }
        let age = now.timeIntervalSince(accepted.at)
        return age < 0 || age > PushRegistrar.staleAfter
    }

    /// Whether the relay should still hold a registration for this token that
    /// covers these topics. What isn't known (nil) counts as covered, as it did
    /// when only the time was saved (#37).
    func covers(token: String, hashes: [String], at now: Date) -> Bool {
        guard let accepted, now.timeIntervalSince(accepted.at) < PushRegistrar.relayExpiry else { return false }
        if let known = accepted.token, known != token { return false }
        guard let known = accepted.hashes else { return true }
        return Set(hashes).isSubset(of: known)
    }

    /// The relay has forgotten the device by itself.
    func isExpired(at now: Date) -> Bool {
        guard let leftAt else { return false }
        return now.timeIntervalSince(leftAt) > PushRegistrar.relayExpiry
    }
}

/// The records, mirrored to the app's own preferences on every change, where
/// the tokens already were (#102). The topic hashes are new there. They say
/// less than the store beside them, which has the topics' names. Neither is
/// ever logged.
final class RelayRecords {

    private(set) var all: [RelayRecord] {
        didSet { if all != oldValue { save() } }
    }
    private let storage: (any SettingsStoring)?

    nonisolated static let key = "ca.pickysysadmin.Pondping.push.relays"
    /// How long a record has to look expired before it's dropped.
    nonisolated static let expiryConfirmation: TimeInterval = 24 * 60 * 60

    /// Reads the records back, adds what a build from before #125 saved, and
    /// works out which one is in use, in case the app ended between saving a
    /// new relay and telling the registrar.
    init(storage: (any SettingsStoring)?, current: URL, now: Date) {
        self.storage = storage
        all = Self.load(from: storage)
        if let storage { importOldFormat(from: storage, current: current) }
        settle(current: current, now: now)
    }

    /// The record for a relay, in use or not.
    subscript(url: URL) -> RelayRecord? { all.first { $0.isFor(url) } }

    // MARK: - Changes

    /// Makes `current` the only relay in use. Derived from the address each
    /// time, not from the move, so a missed or repeated event changes nothing.
    ///
    /// Moving back keeps the relay's tokens, or the next move away would find
    /// nothing to unregister (F-6cbc21f5a6).
    ///
    /// Also drops an old relay's record once the relay has forgotten the
    /// device by itself, after 60 days. **Only when it still looks so a day
    /// later**: a clock set ahead for a moment would otherwise lose every one.
    /// Until then nothing is sent to it.
    func settle(current: URL, now: Date) {
        var kept: [RelayRecord] = []
        var left: [RelayRecord] = []
        for var record in all {
            if record.isFor(current) {
                if record.leftAt != nil {
                    // A wait for its `DELETE` says nothing about a `PUT`.
                    record.notBefore = nil
                    record.isSendOwed = true
                    record.leftAt = nil
                    record.expiredSeenAt = nil
                }
                kept.append(record)
            } else if let leftAt = record.leftAt {
                // The clock was ahead when the reader left.
                if leftAt > now { record.leftAt = now }
                if !record.isExpired(at: now) {
                    record.expiredSeenAt = nil
                } else if let seen = record.expiredSeenAt, seen <= now {
                    if now.timeIntervalSince(seen) >= Self.expiryConfirmation { continue }
                } else {
                    record.expiredSeenAt = now
                }
                kept.append(record)
            } else if !record.tokens.isEmpty {
                record.leftAt = now
                record.accepted = nil
                record.isSendOwed = false
                record.notBefore = nil
                left.append(record)
            }
        }
        // Oldest first, which is also the order the `DELETE`s go in.
        kept += left
        let extra = kept.count { $0.leftAt != nil } - PushRegistrar.maxOldRelays
        if extra > 0 {
            for _ in 0..<extra {
                if let oldest = kept.firstIndex(where: { $0.leftAt != nil }) { kept.remove(at: oldest) }
            }
        }
        all = kept
    }

    /// Before a `PUT`, never after it: from here on the relay may hold `token`.
    func willRegister(_ token: String, with url: URL) {
        update(url, orAdd: true) { record in
            if !record.tokens.contains(token) {
                record.tokens = (record.tokens + [token]).suffix(PushRegistrar.maxSentTokens)
            }
            record.isSendOwed = true
            record.notBefore = nil
        }
    }

    /// Keeps only the token just accepted: an earlier one died when APNs
    /// replaced it.
    func didRegister(_ token: String, hashes: [String], with url: URL, now: Date) {
        update(url) { record in
            record.tokens = [token]
            record.accepted = .init(token: token, hashes: hashes, at: now)
            record.isSendOwed = false
        }
    }

    /// The relay calls the registration a bug, and would answer the same each
    /// time (#102), so it isn't owed. If an earlier `PUT` had no answer,
    /// which topics the relay holds still isn't known.
    func didRefuse(by url: URL, afterUnansweredSend: Bool) {
        update(url) { record in
            record.isSendOwed = false
            if afterUnansweredSend { record.accepted?.hashes = nil }
        }
    }

    func wait(for url: URL, until date: Date) {
        update(url) { $0.notBefore = date }
    }

    func endWaits() {
        all = all.map { record in
            var record = record
            record.notBefore = nil
            return record
        }
    }

    /// The relay answered a `DELETE` for good. An old relay with no token left
    /// has nothing to remember.
    func didUnregister(_ token: String, from url: URL) {
        update(url) { $0.tokens.removeAll { $0 == token } }
        all.removeAll { $0.leftAt != nil && $0.tokens.isEmpty }
    }

    private func update(_ url: URL, orAdd: Bool = false, _ change: (inout RelayRecord) -> Void) {
        if let index = all.firstIndex(where: { $0.isFor(url) }) {
            var record = all[index]
            change(&record)
            all[index] = record
        } else if orAdd {
            var record = RelayRecord(url: url)
            change(&record)
            all.append(record)
        }
    }

    // MARK: - Saving

    private func save() {
        guard let storage else { return }
        let data = all.isEmpty ? nil : try? JSONEncoder().encode(all)
        storage.setString(data.map { String(decoding: $0, as: UTF8.self) }, forKey: Self.key)
    }

    /// One entry of a saved list, nil when it's damaged, so that it doesn't
    /// take the others with it.
    private struct Entry<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: any Decoder) { value = try? Value(from: decoder) }
    }

    private static func list<Value: Decodable>(_ key: String, in storage: any SettingsStoring) -> [Value] {
        guard let text = storage.string(forKey: key),
              let entries = try? JSONDecoder().decode([Entry<Value>].self, from: Data(text.utf8)) else { return [] }
        return entries.compactMap(\.value)
    }

    /// A record that can't be read is dropped, since there's no relay or token
    /// in it to act on. If it was the relay in use, it counts as never
    /// registered, so the next launch or background refresh sends everything.
    /// An old relay forgets the device after 60 days.
    private static func load(from storage: (any SettingsStoring)?) -> [RelayRecord] {
        guard let storage else { return [] }
        let saved: [RelayRecord] = list(key, in: storage)
        return saved.filter { RelayClient.normalizedURL($0.url.absoluteString) != nil }.map { record in
            var record = record
            record.tokens = record.tokens.suffix(PushRegistrar.maxSentTokens)
            if let hashes = record.accepted?.hashes, hashes.count > RelayTargets.maxHashes { record.accepted?.hashes = nil }
            return record
        }
    }

    // MARK: - From before #125

    /// The three values the records replace. Only read here.
    enum OldKey {
        static let lastRegisteredAt = "ca.pickysysadmin.Pondping.push.lastRegisteredAt"
        static let pendingUnregisters = "ca.pickysysadmin.Pondping.push.pendingUnregisters"
        static let sentTokens = "ca.pickysysadmin.Pondping.push.sentTokens"
    }

    private struct OldSentTokens: Decodable {
        let url: URL
        let tokens: [String]
    }

    /// An entry from before #102 has no token, so it doesn't decode: that relay
    /// can't be told which one to forget (`63-slow-relay.md`).
    private struct OldPendingUnregister: Decodable {
        let url: URL
        let token: String
        let since: Date
    }

    /// Adds to the records rather than replacing them, so nothing is lost if an
    /// older build ran in between. The old values go only once the records are
    /// saved.
    private func importOldFormat(from storage: any SettingsStoring, current: URL) {
        let sent = storage.string(forKey: OldKey.sentTokens)
            .flatMap { try? JSONDecoder().decode(OldSentTokens.self, from: Data($0.utf8)) }
        let pending: [OldPendingUnregister] = Self.list(OldKey.pendingUnregisters, in: storage)
        let lastRegistered = storage.double(forKey: OldKey.lastRegisteredAt)

        for entry in pending {
            update(entry.url, orAdd: true) { record in
                record.add([entry.token])
                record.leftAt = max(record.leftAt ?? entry.since, entry.since)
            }
        }
        if let sent {
            update(sent.url, orAdd: true) { record in
                record.add(sent.tokens)
                // Whether its last `PUT` was accepted wasn't saved.
                record.isSendOwed = true
                record.leftAt = nil
            }
        }
        // It didn't say which relay. After a move it may be the old one's.
        if let lastRegistered, sent.map({ RelayRecord(url: $0.url).isFor(current) }) ?? pending.isEmpty {
            update(current, orAdd: true) { record in
                if record.accepted == nil {
                    record.accepted = .init(at: Date(timeIntervalSince1970: lastRegistered))
                }
                record.isSendOwed = true
            }
        }
        for key in [OldKey.sentTokens, OldKey.pendingUnregisters] where storage.string(forKey: key) != nil {
            storage.setString(nil, forKey: key)
        }
        if lastRegistered != nil { storage.setDouble(nil, forKey: OldKey.lastRegisteredAt) }
    }
}

nonisolated extension URL {
    /// Whether two relay addresses are one relay, however they're spelled.
    /// Compared as text, adding `:443` made two relays of one, and the "old"
    /// one's `DELETE` unregistered the device from the relay in use (#125).
    func isSameRelay(as other: URL?) -> Bool {
        guard let other else { return false }
        if self == other { return true }
        return WebOrigin(self)?.isSame(as: WebOrigin(other)) == true
            && path(percentEncoded: true) == other.path(percentEncoded: true)
    }
}

private nonisolated extension RelayRecord {
    mutating func add(_ more: [String]) {
        tokens = (tokens + more.filter { !tokens.contains($0) }).suffix(PushRegistrar.maxSentTokens)
    }
}
