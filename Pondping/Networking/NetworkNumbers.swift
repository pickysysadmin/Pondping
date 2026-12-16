import Foundation

// Checked conversions for numbers that came from a server, the relay or a
// publisher (#54). Swift's integer and `Duration` initializers from a floating
// point value trap on NaN, infinity and anything out of range, and the network
// can send all three: `TimeInterval("nan")` parses, and a `Date` built from
// `Int64.max` seconds holds 2^63, which no `Int64` can. A trap there crashed
// the whole app at every launch (#46), not just the sync of the server that
// sent the value. Any number from the network goes through one of these, or a
// check of its own next to the conversion, before it becomes an integer or a
// `Duration`. The rule is in docs/notes/33-hostile-servers.md.

nonisolated extension BinaryFloatingPoint {
    /// The value clamped into `range`, or nil when it's NaN or infinite (#54).
    ///
    /// `min` and `max` alone don't catch NaN: `min(.nan, 300)` is NaN, which
    /// is how a relay's `Retry-After` reached `Duration.seconds` and trapped
    /// (#46). Infinity is dropped rather than clamped, because no server means
    /// it. It's only something a parser accepted.
    func finiteClamped(to range: ClosedRange<Self>) -> Self? {
        guard isFinite else { return nil }
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

nonisolated extension FixedWidthInteger {
    /// `value` rounded down and clamped to this type's range, with NaN as 0
    /// (#54).
    ///
    /// The bounds are compared as `F`, not as `Self`: `Self.max` often isn't
    /// representable, and `Double(Int64.max)` rounds up to 2^63, which is
    /// exactly the value that made `Int64(_:)` trap in #46. Comparing with `>=`
    /// against the rounded-up bound sends 2^63 to `.max`, and everything below
    /// it is in range.
    init<F: BinaryFloatingPoint>(clampingFloor value: F) {
        let floored = value.rounded(.down)
        if floored.isNaN {
            self = 0
        } else if floored >= F(Self.max) {
            self = .max
        } else if floored <= F(Self.min) {
            self = .min
        } else {
            self.init(floored)
        }
    }
}
