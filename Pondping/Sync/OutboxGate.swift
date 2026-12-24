//
//  OutboxGate.swift
//  Pondping
//

import Foundation

/// Which topics' queued read clears and server deletes may go out (#123).
///
/// Both name a whole sequence, so one that goes out before an update to that
/// sequence was fetched marks the update read, or deletes it, on every device
/// (#99, X-472e587e9f). Storing the update cancels the queued row, but it has
/// to be fetched first.
///
/// **Closed unless opened.** It used to be a set of servers known to be
/// waiting, and every moment nobody had listed sent too much: a stream
/// reconnecting, a timer while the app was away, a background refresh cut
/// short. Now a path that forgets the rule sends nothing.
///
/// **A topic, not a server.** An update only ever cancels a row of its own
/// topic, so a topic whose polls keep failing doesn't hold up the others.
struct OutboxGate {

    private enum Opening {
        /// The live stream brings each update as it's published, so it lasts
        /// until something closes it.
        case untilClosed
        /// Nothing is listening, so what was fetched goes out of date.
        case until(ContinuousClock.Instant)
    }

    private var openings: [UUID: Opening] = [:]
    /// Counts gaps, so a catch-up can tell whether one began after it did.
    private var gaps = 0
    private var lastGap: [UUID: Int] = [:]
    private var lastGapEverywhere = 0

    /// To take before asking the server, and hand to `open`.
    var ticket: Int { gaps }

    /// These topics may have missed something from now on.
    mutating func close(_ topics: some Sequence<UUID>) {
        gaps += 1
        for topic in topics {
            openings[topic] = nil
            lastGap[topic] = gaps
        }
    }

    mutating func closeAll() {
        gaps += 1
        lastGapEverywhere = gaps
        openings = [:]
        lastGap = [:]
    }

    /// Closes the topics no stream is listening to.
    mutating func closeExpiring() {
        openings = openings.filter { if case .untilClosed = $0.value { true } else { false } }
    }

    /// A topic is caught up. False, and still closed, if a gap began after
    /// `ticket` was taken: the poll may have been answered before it.
    ///
    /// - Parameter expiry: when it closes by itself. Nil only while a stream
    ///   is listening, or for a topic that can't be caught up.
    mutating func open(_ topic: UUID, since ticket: Int, expiry: ContinuousClock.Instant?) -> Bool {
        guard ticket >= max(lastGap[topic] ?? 0, lastGapEverywhere) else { return false }
        openings[topic] = expiry.map(Opening.until) ?? .untilClosed
        return true
    }

    func isOpen(_ topic: UUID, at now: ContinuousClock.Instant) -> Bool {
        switch openings[topic] {
        case .untilClosed: true
        case .until(let expiry): now < expiry
        case nil: false
        }
    }
}
