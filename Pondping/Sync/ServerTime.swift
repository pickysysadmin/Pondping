//
//  ServerTime.swift
//  Pondping
//

import Foundation

/// Which servers have been slow, and whether there's little time for any of
/// them (#103). Shared by everything that visits servers in turn: catch-up,
/// the two outboxes and the attachment sweep.
///
/// Each of them used to keep its own idea of "slow", and only running past a
/// deadline counted. A server that answered, failed or was cut off by iOS
/// just before its deadline was never slow, so it went first every time and
/// the others got what was left. Now the time a server *used* decides,
/// however the work ended.
///
/// The marks are saved, because iOS often launches the app just for a
/// background refresh, and a mark kept in memory was gone by then.
@MainActor
final class ServerTime {

    /// Marks are kept apart: a server that polls quickly but trickles its
    /// files would otherwise be cleared by every catch-up.
    enum Work: String, CaseIterable {
        case catchUp, readSync, deleteSync, attachments
    }

    /// True during a background refresh on iOS, which gets about 30 s for
    /// every server and every step. Each worker then uses its short limits.
    var isShort = false

    private var slow: [Work: [UUID]] = [:]
    private let storage: (any SettingsStoring)?

    /// Without `storage`, the marks last as long as this does.
    init(storage: (any SettingsStoring)? = nil) {
        self.storage = storage
        for work in Work.allCases {
            slow[work] = storage?.string(forKey: Self.key(work))?
                .split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        }
    }

    /// The servers to visit after all the others, the one marked longest ago
    /// first, so two slow servers take turns at being last.
    func slowServers(_ work: Work) -> [UUID] {
        slow[work] ?? []
    }

    func markSlow(_ serverID: UUID, _ work: Work) {
        guard slowServers(work).last != serverID else { return }
        set(slowServers(work).filter { $0 != serverID } + [serverID], work)
    }

    func clearSlow(_ serverID: UUID, _ work: Work) {
        guard slowServers(work).contains(serverID) else { return }
        set(slowServers(work).filter { $0 != serverID }, work)
    }

    /// Drops a removed server's marks.
    func forget(_ serverID: UUID) {
        for work in Work.allCases { clearSlow(serverID, work) }
    }

    /// Whether using this much of `budget` makes a server slow: half of it,
    /// or ten seconds. It only decides the order, so an honest server with a
    /// lot to send loses nothing but its place.
    static func isSlow(_ used: Duration, of budget: Duration) -> Bool {
        used > min(.seconds(10), budget / 2)
    }

    private func set(_ ids: [UUID], _ work: Work) {
        slow[work] = ids
        storage?.setString(ids.isEmpty ? nil : ids.map(\.uuidString).joined(separator: ","), forKey: Self.key(work))
    }

    private static func key(_ work: Work) -> String { "sync.slowServers.\(work.rawValue)" }
}

/// The time each server used in one refresh, drain or sweep.
struct ServerTally {
    private var used: [UUID: Duration] = [:]

    func time(_ serverID: UUID) -> Duration { used[serverID] ?? .zero }

    mutating func add(_ time: Duration, for serverID: UUID) {
        used[serverID, default: .zero] += time
    }

    /// Whether no server used more. When iOS ends the work, this is the
    /// server to blame, not whichever one was being visited at that moment.
    func usedMost(_ serverID: UUID) -> Bool {
        used.values.allSatisfy { $0 <= time(serverID) }
    }
}
