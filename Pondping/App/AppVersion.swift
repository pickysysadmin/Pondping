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
