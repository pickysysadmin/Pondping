//
//  NetworkNumbersTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The checked conversions every network number goes through before it
/// becomes an integer or a `Duration` (#54). Swift's own initializers trap on
/// these inputs; the helpers have to clamp or drop them instead. The values
/// are the ones a hostile server or relay can actually produce: NaN and
/// infinity from a parsed header, and 2^63 from a `Date` built from `Int64.max`
/// seconds (#46).
@Suite("Checked conversions for network numbers (#54)")
struct NetworkNumbersTests {

    // THREAT-MODEL G4
    @Test(
        "A double rounds down and clamps into Int64, with NaN as 0",
        arguments: [
            (1_700_000_000.9, Int64(1_700_000_000)),
            (-1.5, -2),
            (0, 0),
            (.nan, 0),
            (.infinity, .max),
            (-.infinity, .min),
            (1e300, .max),
            (-1e300, .min),
            // `Double(Int64.max)` is 2^63, the value that trapped in #46.
            (Double(Int64.max), .max),
            (-9_223_372_036_854_775_808.0, .min),
            // The largest double below 2^63 is in range and kept exactly.
            (9_223_372_036_854_774_784.0, 9_223_372_036_854_774_784),
        ] as [(Double, Int64)]
    )
    func int64(value: Double, expected: Int64) {
        #expect(Int64(clampingFloor: value) == expected)
    }

    // THREAT-MODEL G4
    @Test("Narrow and unsigned integers clamp the same way")
    func otherIntegers() {
        #expect(UInt8(clampingFloor: 300.0) == 255)
        #expect(UInt8(clampingFloor: -1.0) == 0)
        #expect(UInt8(clampingFloor: Double.nan) == 0)
        #expect(Int32(clampingFloor: Double(Int32.max)) == .max)
        #expect(Int32(clampingFloor: Double(Int32.max) - 0.5) == Int32.max - 1)
        #expect(Int(clampingFloor: Float.infinity) == .max)
        #expect(UInt64(clampingFloor: Double(UInt64.max)) == .max)
    }

    // THREAT-MODEL G4
    @Test(
        "A double is clamped into the range, or dropped when it isn't finite",
        arguments: [
            (150.0, 150.0 as Double?),
            (900, 300),
            (-5, 0),
            (.nan, nil),
            (.infinity, nil),
            (-.infinity, nil),
            (.greatestFiniteMagnitude, 300),
        ] as [(Double, Double?)]
    )
    func finiteClamped(value: Double, expected: Double?) {
        #expect(value.finiteClamped(to: 0...300) == expected)
    }

    // THREAT-MODEL G4
    @Test("Every clamped value makes a Duration without trapping")
    func durations() {
        for value in [Double.nan, .infinity, -.infinity, -1e30, 1e30, .greatestFiniteMagnitude, 42] {
            if let seconds = value.finiteClamped(to: 0...300) {
                #expect(Duration.seconds(seconds) <= .seconds(300))
            }
        }
    }
}
