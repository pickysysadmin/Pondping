//
//  AppVersion.swift
//  Pondping
//

import Foundation

/// The marketing version and build number Xcode stamps into the bundle, for
/// Settings' About section (#9). Copied from Pondscroll.
///
/// `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` are build settings, so the
/// only honest source for them at runtime is `Info.plist` — hard-coding a
/// version string in Swift is how a shipped build ends up claiming to be a
/// different one. Both keys are read through `describe(info:)` rather than
/// directly off `Bundle.main` so the formatting is testable without a bundle.
nonisolated enum AppVersion {

    /// `Info.plist`'s `CFBundleShortVersionString` — Xcode's `MARKETING_VERSION`.
    static let short = describeShort(info: Bundle.main.infoDictionary)

    /// `Info.plist`'s `CFBundleVersion` — Xcode's `CURRENT_PROJECT_VERSION`.
    static let build = describeBuild(info: Bundle.main.infoDictionary)

    /// When this build was made, for telling a fresh install from a stale one
    /// (#61). `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` don't change
    /// between development builds, so before this row About looked the same
    /// for a build from weeks ago and one from a minute ago.
    static let built = describeBuilt(info: buildStamp())

    /// The key the "Stamp Build Date" Run Script phase writes, as ISO 8601 UTC.
    static let buildDateKey = "PondpingBuildDate"

    /// The phase's `BuildStamp.plist`, or `nil` when it's missing.
    ///
    /// A Run Script phase stamps it on every build, Debug and Release (#61),
    /// rather than the executable's modification date being read at runtime:
    /// an App Store install's binary is re-encrypted by Apple, and nothing
    /// promises an installer keeps file dates, while a value inside the signed
    /// bundle survives any install. It's its own file rather than an Info.plist
    /// key because Info.plist is another build task's output, and user script
    /// sandboxing only lets a script write the files it declares. Not
    /// `__DATE__` or a Swift literal, which change only when a file recompiles.
    private static func buildStamp() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "BuildStamp", withExtension: "plist"),
              let data = try? Data(contentsOf: url) // network-rule: a file inside the app bundle
        else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    /// The build's date and time as `2026-12-16 19:02`: an ISO date and a
    /// 24-hour clock in `timeZone`, the reader's own by default. Fixed rather
    /// than locale-formatted, Eric's call, so it reads the same on every
    /// device. `—` when the stamp is missing or unparseable.
    static func describeBuilt(info: [String: Any]?, timeZone: TimeZone = .current) -> String {
        guard let stamp = string(info, buildDateKey),
              let date = try? Date(stamp, strategy: .iso8601)
        else { return "—" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute
        else { return "—" }
        return String(format: "%04d-%02d-%02d %02d:%02d", year, month, day, hour, minute)
    }

    /// The version alone, or `—` when the key is missing.
    ///
    /// A missing key means a broken build rather than a state worth reporting
    /// in detail, so this degrades to a placeholder instead of crashing the
    /// Settings screen it's drawn in.
    static func describeShort(info: [String: Any]?) -> String {
        string(info, "CFBundleShortVersionString") ?? "—"
    }

    /// The build alone, or `—` when the key is missing.
    static func describeBuild(info: [String: Any]?) -> String {
        string(info, "CFBundleVersion") ?? "—"
    }

    /// Non-empty strings only. A key present but blank is as useless as a key
    /// that isn't there, so both read as missing.
    private static func string(_ info: [String: Any]?, _ key: String) -> String? {
        guard let value = info?[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
