//
//  AppContact.swift
//  Pondping
//

import Foundation

/// Where people reach the developer (#76). Copied from Pondscroll's
/// `AppContact`.
nonisolated enum AppContact {

    static let email = "eric@pickysysadmin.ca"

    /// Linked from About (#77). The page has to be up before v1 ships (#18).
    static let website = URL(string: "https://pondping.pickysysadmin.ca/")!

    /// Linked from About (#78) because App Review guideline 5.1.1 wants the policy
    /// reachable inside the app. It must be the same URL as App Store Connect's privacy
    /// policy field (#18). The trailing slash is the canonical form: Pondscroll's host
    /// redirects `/privacy` to `/privacy/`, and a redirect is one more hop for nothing.
    static let privacyPolicy = URL(string: "https://pondping.pickysysadmin.ca/privacy/")!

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
