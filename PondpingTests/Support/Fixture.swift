//
//  Fixture.swift
//  PondpingTests
//

import Foundation
@testable import Pondping

/// Loads the ntfy responses in `PondpingTests/Fixtures/`. Copied from
/// Pondscroll (#3).
///
/// The fixtures follow the server's `model.Message` JSON tags field for field,
/// including the `omitempty` habits (absent rather than empty).
nonisolated enum Fixture {

    /// `Bundle.module` doesn't exist outside SwiftPM, and Swift Testing has no
    /// test-case class to hang `Bundle(for:)` off, so an empty anchor class
    /// stands in.
    private final class Anchor {}

    static var bundle: Bundle { Bundle(for: Anchor.self) }

    static func data(_ name: String, extension ext: String = "json") -> Data {
        guard let url = bundle.url(forResource: name, withExtension: ext) else {
            fatalError("Missing fixture \(name).\(ext). Is it in the test target's resources?")
        }
        return try! Data(contentsOf: url)
    }

    static func message(_ name: String) throws -> NtfyMessage {
        try JSONDecoder().decode(NtfyMessage.self, from: data(name))
    }

    /// One stream line, newline included, as the server writes it.
    static func line(_ name: String) -> Data {
        var line = data(name)
        while line.last == 0x0A { line.removeLast() }
        line.append(0x0A)
        return line
    }
}
