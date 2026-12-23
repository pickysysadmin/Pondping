//
//  MenuBarTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping
#if os(macOS)
import AppKit
import ServiceManagement
#endif

/// The Mac's menu bar extra and Open at Login (#21).
@Suite("Menu bar and login item")
@MainActor
struct MenuBarTests {

    // MARK: - Menu bar model

    @Test("The menu lists the newest unread messages, newest first, with their topic")
    func newestUnread() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.rename(subscriptionID: subscription.id, to: "Home")
        try await store.upsert(Sample.messages(3), subscriptionID: subscription.id, advancesSyncMarker: true)
        try await store.setRead(MessageID(subscriptionID: subscription.id, ntfyID: "m1"), true)

        let model = MenuBarModel(subscriptions: store, messages: store)
        await model.load()

        #expect(model.unreadCount == 2)
        #expect(model.items.map(\.id.ntfyID) == ["m2", "m0"])
        #expect(model.items.allSatisfy { $0.topic == "Home" })
    }

    @Test("At most ten messages, however many are unread")
    func itemLimit() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        try await store.upsert(Sample.messages(15), subscriptionID: subscription.id, advancesSyncMarker: true)

        let model = MenuBarModel(subscriptions: store, messages: store)
        await model.load()

        #expect(model.unreadCount == 15)
        #expect(model.items.count == MenuBarModel.itemLimit)
        #expect(model.items.first?.id.ntfyID == "m14")
    }

    /// The Dock badge's rule. A muted topic's newer messages mustn't push an
    /// unmuted topic's off the menu either.
    @Test("Muted topics are left out of the count and the list")
    func mutedTopics() async throws {
        let (store, quiet) = try await makeStoreWithSubscription(topic: "quiet")
        let server = try #require(try await store.servers().first)
        let loud = try await store.addSubscription(topic: "loud", serverID: server.id)
        try await store.setMuted(true, subscriptionID: loud.id)
        try await store.upsert(
            Sample.messages(2, from: TestDate.reference),
            subscriptionID: quiet.id,
            advancesSyncMarker: true
        )
        try await store.upsert(
            Sample.messages(12, from: TestDate.reference.addingTimeInterval(3_600)),
            subscriptionID: loud.id,
            advancesSyncMarker: true
        )

        let model = MenuBarModel(subscriptions: store, messages: store)
        await model.load()

        #expect(model.unreadCount == 2)
        #expect(model.items.map(\.id.subscriptionID) == [quiet.id, quiet.id])
    }

    /// A row can be a markdown parse, and a publisher decides how often this
    /// runs. The gap is compared with what the rows cost on this machine now,
    /// and the best of a few tries counts, so a busy machine can't fail it;
    /// rows built on the main actor hold it for all of that every time.
    // THREAT-MODEL I18c
    @Test("F-1263c9d22d: the main actor stays free while the menu's rows are built", .timeLimit(.minutes(1)))
    func rowsAreBuiltOffTheMainActor() async throws {
        let (store, subscription) = try await makeStoreWithSubscription()
        let body = String(repeating: "- ", count: 20) + String(repeating: "a\n", count: 1_000)
        let messages = try (0..<MenuBarModel.itemLimit).map { index in
            let line: [String: Any] = [
                "id": "slow\(index)", "time": 1_700_000_000 + index, "event": "message",
                "topic": "t", "message": body, "content_type": "text/markdown",
            ]
            return try JSONDecoder().decode(NtfyMessage.self, from: JSONSerialization.data(withJSONObject: line))
        }
        try await store.upsert(messages, subscriptionID: subscription.id, advancesSyncMarker: true)
        let stored = try await store.messages(matching: MessageQuery(unreadOnly: true))
        try #require(stored.count == MenuBarModel.itemLimit)
        let clock = ContinuousClock()

        var tries: [(gap: Duration, cost: Duration)] = []
        for _ in 0..<5 {
            let cost = clock.measure { for message in stored { _ = MessageRow(message) } }
            // A new model each time, so nothing is cached.
            let model = MenuBarModel(subscriptions: store, messages: store)
            var isLoading = true
            let load = Task {
                await model.load()
                isLoading = false
            }
            var longestGap = Duration.zero
            var last = clock.now
            while isLoading {
                try await Task.sleep(for: .milliseconds(1))
                longestGap = max(longestGap, clock.now - last)
                last = clock.now
            }
            await load.value
            #expect(model.items.count == MenuBarModel.itemLimit)
            tries.append((longestGap, cost))
            if longestGap < cost / 2 { return }
        }
        Issue.record("the main actor was held in every try: \(tries)")
    }

    @Test("A long headline is cut at a word, with an ellipsis")
    func shortened() {
        #expect(MenuBarModel.shortened("Short") == "Short")
        #expect(MenuBarModel.shortened("Disk usage above eighty percent", to: 20) == "Disk usage above…")
        #expect(MenuBarModel.shortened("Backup finished, then more", to: 17) == "Backup finished…")
        #expect(MenuBarModel.shortened("⚠️ (Front) door opened twice", to: 12) == "⚠️ (Front)…")
        #expect(MenuBarModel.shortened("Supercalifragilistic", to: 5) == "Super…")
    }

    #if os(macOS)
    // MARK: - Login item

    @Test("The toggle follows the system's status, including one waiting for approval")
    func loginItemStatus() {
        let service = FakeLoginItemService(status: .notRegistered)
        let item = LoginItem(service: service)
        #expect(!item.isEnabled)

        item.setEnabled(true)
        #expect(item.isEnabled)
        #expect(!item.requiresApproval)

        // Switched off in System Settings ▸ Login Items while Settings was
        // closed: it's still on, but needs the reader's approval there.
        service.status = .requiresApproval
        item.refresh()
        #expect(item.isEnabled)
        #expect(item.requiresApproval)

        item.setEnabled(false)
        #expect(!item.isEnabled)
    }

    @Test("A failed change is reported, and the toggle keeps the real status")
    func loginItemFailure() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.failure = CocoaError(.featureUnsupported)
        let item = LoginItem(service: service)
        item.setEnabled(true)
        #expect(!item.isEnabled)
        #expect(item.failure != nil)
    }

    @Test("Only an open-application event marked as a login item is a login launch")
    func loginLaunchEvent() {
        func openEvent(_ propData: OSType?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEOpenApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            if let propData {
                event.setParam(NSAppleEventDescriptor(enumCode: propData), forKeyword: AEKeyword(keyAEPropData))
            }
            return event
        }
        #expect(LoginItem.isLoginLaunch(openEvent(OSType(keyAELaunchedAsLogInItem))))
        #expect(!LoginItem.isLoginLaunch(openEvent(nil)))
        #expect(!LoginItem.isLoginLaunch(openEvent(OSType(keyAELaunchedAsServiceItem))))
        #expect(!LoginItem.isLoginLaunch(nil))

        let reopen = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        reopen.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )
        #expect(!LoginItem.isLoginLaunch(reopen))
    }
    #endif
}

#if os(macOS)
private final class FakeLoginItemService: LoginItemService {
    var status: SMAppService.Status
    var failure: (any Error)?

    init(status: SMAppService.Status) {
        self.status = status
    }

    func register() throws {
        if let failure { throw failure }
        status = .enabled
    }

    func unregister() throws {
        if let failure { throw failure }
        status = .notRegistered
    }
}
#endif
