//
//  UITestFixtureTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Pins the shape of the corpus the UI tests will assert against (#4).
///
/// A malformed payload makes `UITestFixture.seed` log and return, and every UI
/// test then fails on missing rows with no clue why. This suite catches that.
@Suite("UI test fixture")
struct UITestFixtureTests {

    @Test("Seeds the servers, subscriptions and messages it claims to")
    func seedsWhatItClaims() async throws {
        let store = try makeTestStore()
        await UITestFixture.seed(into: store)

        #expect(try await store.servers().count == UITestFixture.serverCount)
        let subscriptions = try await store.subscriptions()
        #expect(subscriptions.map(\.topic) == UITestFixture.topics.map(\.topic))
        #expect(subscriptions.contains { $0.displayName == "Backups" })
        #expect(subscriptions.contains { $0.isMuted })

        let messages = try await store.messages(matching: MessageQuery())
        #expect(messages.count == UITestFixture.messageCount)
        #expect(messages.count == 50)
        #expect(try await store.unreadCounts().total == UITestFixture.unreadCount)
        #expect(UITestFixture.unreadCount == 38)
    }

    @Test("Every message decoded with the features #7 renders, all in the past")
    func messagesAreComplete() async throws {
        let store = try makeTestStore()
        let now = Date.now
        await UITestFixture.seed(into: store, now: now)

        let messages = try await store.messages(matching: MessageQuery())
        #expect(messages.allSatisfy { $0.time < now })
        #expect(messages.allSatisfy { $0.title != nil && !$0.body.isEmpty })
        #expect(messages.contains { $0.isMarkdown })
        #expect(messages.contains { $0.priority == 5 && !$0.tags.isEmpty })
        // Every priority inbox (#41) has unread messages to show.
        #expect(Set(messages.filter { !$0.isRead }.map(\.priority)) == [1, 2, 3, 4, 5])
        #expect(messages.contains { !$0.actions.isEmpty })
        #expect(messages.filter { $0.actions.contains { $0.kind == .http } }.map(\.ntfyID) == ["fx0m2"])
        #expect(messages.contains { $0.attachment != nil })
    }

    @Test("Seeding twice changes nothing")
    func idempotent() async throws {
        let store = try makeTestStore()
        await UITestFixture.seed(into: store)
        await UITestFixture.seed(into: store)

        #expect(try await store.subscriptions().count == UITestFixture.topics.count)
        #expect(try await store.messages(matching: MessageQuery()).count == UITestFixture.messageCount)
    }
}
