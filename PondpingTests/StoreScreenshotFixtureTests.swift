//
//  StoreScreenshotFixtureTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The screenshots' made-up messages (#142). A payload the store refuses only
/// logs a line, and the shots would be taken without it.
@Suite("Store screenshot fixture")
struct StoreScreenshotFixtureTests {

    @Test("Seeds every topic and message, none of them newer than the clock")
    func seedsEverything() async throws {
        let store = try makeTestStore()
        let now = StoreScreenshotFixture.clock()
        await StoreScreenshotFixture.seed(into: store, files: nil, now: now)

        let topics = StoreScreenshotFixture.topics
        #expect(try await store.subscriptions().count == topics.count)
        let messages = try await store.messages(matching: MessageQuery())
        #expect(Set(messages.map(\.ntfyID)) == Set(topics.flatMap(\.messages).map(\.id)))
        #expect(messages.allSatisfy { $0.time <= now })
        #expect(messages.filter(\.isRead).count == topics.flatMap(\.messages).filter(\.isRead).count)

        // What `StoreScreenshotTests` opens.
        #expect(messages.first { $0.ntfyID == StoreScreenshotFixture.markdownMessageID }?.isMarkdown == true)
        #expect(messages.first { $0.ntfyID == StoreScreenshotFixture.imageMessageID }?.attachment != nil)
    }

    @Test("The clock is 9:41, or now when that's earlier")
    func clockMatchesTheStatusBar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let shown = midnight.addingTimeInterval(9 * 3_600 + 41 * 60)
        #expect(StoreScreenshotFixture.clock(now: midnight.addingTimeInterval(50_000), calendar: calendar) == shown)
        #expect(StoreScreenshotFixture.clock(now: midnight.addingTimeInterval(100), calendar: calendar) == midnight.addingTimeInterval(100))
    }
}
