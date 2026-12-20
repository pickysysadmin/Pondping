//
//  AppContactTests.swift
//  PondpingTests
//

import Testing
import Foundation
@testable import Pondping

@Suite("App contact details")
struct AppContactTests {

    @Test("The feedback link addresses the developer and names the build (#76)")
    func feedbackURL() {
        let url = AppContact.feedbackURL(version: "1.0 (2)")
        #expect(url.scheme == "mailto")
        #expect(url.absoluteString == "mailto:eric@pickysysadmin.ca?subject=Pondping%201.0%20(2)%20feedback")
    }

    @Test("The feedback link prefills nothing but the subject (#76)")
    func feedbackURLHasNoBody() throws {
        let components = try #require(URLComponents(url: AppContact.feedbackURL(), resolvingAgainstBaseURL: false))
        #expect(components.path == AppContact.email)
        #expect(components.queryItems?.map(\.name) == ["subject"])
        let subject = try #require(components.queryItems?.first?.value)
        #expect(subject.contains(AppVersion.short))
        #expect(subject.contains(AppVersion.build))
    }
}
