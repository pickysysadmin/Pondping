//
//  ServerTime.swift
//  Pondping
//

import Foundation

/// Whether there's little time for the servers, and what counts as slow
/// (#103, #111).
///
/// It used to keep an order too, slow servers last. Since each has a lane of
/// its own (#114), nobody waits behind one.
@MainActor
final class ServerTime {

    /// True during a background refresh on iOS, which gets about 30 s for
    /// every step. Catch-up then stops at its short deadline.
    var isShort = false

    /// Whether using this much of `budget` makes a server slow: half of it,
    /// or ten seconds. Settings says so (#111).
    static func isSlow(_ used: Duration, of budget: Duration) -> Bool {
        used > min(.seconds(10), budget / 2)
    }
}
