//
//  MessageListRowTests.swift
//  PondpingTests
//

import Foundation
import SwiftUI
import Testing
@testable import Pondping

/// How the list draws its rows around the last-read divider (#132).
@Suite("Message list rows")
@MainActor
struct MessageListRowTests {

    // MARK: - The split

    /// `m0` first, whichever way the list reads.
    private func group(_ count: Int) -> MessageGroup {
        let rows = (0..<count).map { MessageRow(snapshot("m\($0)")) }
        return MessageGroup(day: TestDate.reference, title: "TODAY", rows: rows)
    }

    private static let subscription = UUID()

    private func messageID(_ index: Int) -> MessageID {
        MessageID(subscriptionID: Self.subscription, ntfyID: "m\(index)")
    }

    private func snapshot(_ id: String) -> MessageSnapshot {
        MessageSnapshot(
            id: MessageID(subscriptionID: Self.subscription, ntfyID: id),
            sequenceID: id, time: TestDate.reference, title: "Title", body: "Body",
            isMarkdown: false, priority: 3, tags: [], click: nil, icon: nil,
            actions: [], isRead: false, readAt: nil, attachment: nil
        )
    }

    @Test("The divider goes below its row newest-first, and above it oldest-first")
    func splitAtDivider() {
        let newest = group(5).runs(aroundDividerAt: messageID(2), order: .newestFirst)
        #expect(newest.above.map(\.message.ntfyID) == ["m0", "m1", "m2"])
        #expect(newest.below.map(\.message.ntfyID) == ["m3", "m4"])
        #expect(newest.hasDivider)

        let oldest = group(5).runs(aroundDividerAt: messageID(2), order: .oldestFirst)
        #expect(oldest.above.map(\.message.ntfyID) == ["m0", "m1"])
        #expect(oldest.below.map(\.message.ntfyID) == ["m2", "m3", "m4"])
        #expect(oldest.hasDivider)
    }

    @Test("Without the divider, every row stays in the run it's in once an older page brings it",
          arguments: [MessageOrder.newestFirst, .oldestFirst])
    func noDivider(order: MessageOrder) {
        for divider in [nil, messageID(99)] {
            let runs = group(3).runs(aroundDividerAt: divider, order: order)
            #expect(!runs.hasDivider)
            #expect(runs.above.count == (order == .newestFirst ? 3 : 0))
            #expect(runs.below.count == (order == .newestFirst ? 0 : 3))
        }
    }

    // MARK: - What a reload builds

    #if os(iOS)
    /// SwiftUI counts a list's rows on each reload. When a row can be more or
    /// fewer than one view, it has to build them all to do it (#132). The
    /// real list is hosted here, because the cause is in the view's type and
    /// nothing else shows it.
    @Test("A new message builds the rows on screen, not every loaded row")
    func reloadBuildsOnlyVisibleRows() async throws {
        let suite = "ca.pickysysadmin.Pondping.messageListRowTests"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(location: .inMemory, defaultsSuite: suite)
        let server = try await environment.store.addServer(
            try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: false
        )
        let topic = try await environment.store.addSubscription(topic: "alerts", serverID: server.id)
        try await environment.store.upsert(Sample.messages(400), subscriptionID: topic.id, advancesSyncMarker: true)
        let list = environment.messageList
        list.setReadFilter(.all)
        list.setScope(.subscription(topic.id))
        await list.load()
        #expect(list.matchCount == 400)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            MessageListView(
                scope: .subscription(topic.id), path: .constant([]), pendingMessageID: .constant(nil)
            )
        }.environment(environment))
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))

        let before = MessageListView.rowsBuilt
        #expect(before > 0, "the list drew no rows, so this test would prove nothing")
        let newest = TestDate.reference.addingTimeInterval(86_400)
        try await environment.store.upsert(
            [Sample.message("new", at: newest)], subscriptionID: topic.id, advancesSyncMarker: true
        )
        await list.load()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let built = MessageListView.rowsBuilt - before
        #expect(built > 0)
        #expect(built < 200, "a reload built \(built) rows of 401")
    }
    #endif
}
