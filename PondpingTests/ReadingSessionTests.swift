//
//  ReadingSessionTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// What was on screen has to survive the process being killed in the
/// background, so it's written down as it changes and read back at launch
/// (#5). Adapted from Pondscroll's suite.
@Suite("Reading session")
struct ReadingSessionTests {

    private let scopeKey = "ca.pickysysadmin.Pondping.session.scope"
    private let filterKey = "ca.pickysysadmin.Pondping.session.readFilter"

    private func store() -> (ReadingSessionStore, InMemorySettingsStore) {
        let storage = InMemorySettingsStore()
        return (ReadingSessionStore(storage: storage), storage)
    }

    @Test("A launch with nothing stored restores nothing")
    func emptyStoreIsEmptySession() {
        let (session, _) = store()
        #expect(session.load() == .empty)
    }

    @Test("Every scope round trips")
    func scopesRoundTrip() {
        let (session, _) = store()
        for scope in [MessageScope.all, .subscription(UUID())] {
            session.setScope(scope)
            #expect(session.load().scope == scope)
        }
        session.setScope(nil)
        #expect(session.load().scope == nil)
    }

    @Test("Every filter round trips")
    func filtersRoundTrip() {
        let (session, _) = store()
        for filter in ReadFilter.allCases {
            session.setReadFilter(filter)
            #expect(session.load().readFilter == filter)
        }
    }

    /// The two fields have different owners, so writing one must not carry a
    /// stale copy of the other back out.
    @Test("Writing one field leaves the other alone")
    func fieldsAreIndependent() {
        let (session, _) = store()
        let id = UUID()
        session.setScope(.subscription(id))
        session.setReadFilter(.all)

        session.setScope(.all)
        #expect(session.load() == ReadingSession(scope: .all, readFilter: .all))

        session.setReadFilter(.unread)
        #expect(session.load() == ReadingSession(scope: .all, readFilter: .unread))
    }

    /// A value from a future build, or a truncated one. The launch state is a
    /// worse restore; a scope pointing at nothing is a bug.
    @Test("Unreadable stored values restore nothing rather than something wrong")
    func garbageIsIgnored() {
        let (session, storage) = store()
        for value in ["", "subscription:", "subscription:not-a-uuid", "everything", "Subscription:\(UUID().uuidString)"] {
            storage.setString(value, forKey: scopeKey)
            #expect(session.load().scope == nil, "\(value)")
        }
        storage.setString("neither", forKey: filterKey)
        #expect(session.load().readFilter == nil)
    }

    @Test("Clearing forgets both")
    func clearForgetsEverything() {
        let (session, _) = store()
        session.setScope(.subscription(UUID()))
        session.setReadFilter(.all)

        session.clear()

        #expect(session.load() == .empty)
    }

    @Test("The open message round trips, and garbage restores nothing (#7)")
    func openMessageRoundTrips() {
        let (session, storage) = store()
        let id = MessageID(subscriptionID: UUID(), ntfyID: "AbC123")
        session.setOpenMessageID(id)
        #expect(session.load().openMessageID == id)

        session.setOpenMessageID(nil)
        #expect(session.load().openMessageID == nil)

        for garbage in ["", "not-a-uuid/abc", "\(UUID().uuidString)/", "\(UUID().uuidString)"] {
            storage.setString(garbage, forKey: "ca.pickysysadmin.Pondping.session.openMessage")
            #expect(session.load().openMessageID == nil, "\(garbage)")
        }
    }

    @Test("Clearing forgets the open message too")
    func clearForgetsOpenMessage() {
        let (session, _) = store()
        session.setOpenMessageID(MessageID(subscriptionID: UUID(), ntfyID: "m1"))
        session.clear()
        #expect(session.load().openMessageID == nil)
    }
}
