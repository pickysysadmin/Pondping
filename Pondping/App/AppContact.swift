//
//  AppContact.swift
//  Pondping
//

import Foundation

/// Where people reach the developer (#76). Copied from Pondscroll's
/// `AppContact`; the privacy policy URL joins it with its own issue.
nonisolated enum AppContact {

    static let email = "eric@pickysysadmin.ca"

    /// Linked from About (#77). The page has to be up before v1 ships (#18).
    static let website = URL(string: "https://pondping.pickysysadmin.ca/")!

    /// The version and build go in the subject so a report says which build
    /// it's about. There is deliberately no prefilled body: nothing about the
    /// reader's servers or topics should leave the app without them typing it
    /// (Principle 1).
    static func feedbackURL(version: String = "\(AppVersion.short) (\(AppVersion.build))") -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = email
        components.queryItems = [URLQueryItem(name: "subject", value: "Pondping \(version) feedback")]
        return components.url ?? URL(string: "mailto:\(email)")!
    }
}
