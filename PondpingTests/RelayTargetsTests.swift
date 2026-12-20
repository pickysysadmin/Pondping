//
//  RelayTargetsTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Hash matching (#12): what the app registers with the relay, and how a
/// push's hash finds its way back to a subscription.
@Suite("Relay targets and payloads")
struct RelayTargetsTests {

    /// `printf 'https://ntfy.example.com/alerts' | shasum -a 256`, worked out
    /// apart from the app, so the test pins ntfy's formula rather than our
    /// own implementation of it.
    nonisolated static let alertsHash = "2e75b7cd90bb474c86f1baf05af676fb2f58e53a3f9b7e2872825dda667354ae"

    // THREAT-MODEL I26
    @Test("A topic hashes to what ntfy sends upstream")
    func hashMatchesNtfy() {
        let subscription = PushSample.subscription("alerts")
        let targets = RelayTargets(servers: [PushSample.server()], subscriptions: [subscription])
        #expect(targets.hashes == [Self.alertsHash])
        #expect(targets.target(for: Self.alertsHash)?.subscription.id == subscription.id)
    }

    @Test("The server's reported base-url wins over the typed address when it's the same origin")
    func reportedBaseURLWins() {
        let server = PushSample.server("https://ntfy.example.com:443", reportedBaseURL: "https://ntfy.example.com")
        let targets = RelayTargets(servers: [server], subscriptions: [PushSample.subscription("alerts")])
        #expect(targets.hashes == [Self.alertsHash])
    }

    @Test("F-d029f96f54: a server that reports another server's address can't take over its pushes")
    func f_d029f96f54_reportedBaseURLCantClaimAnotherServer() {
        let hostile = PushSample.server("https://hostile.example", id: UUID(), reportedBaseURL: "https://ntfy.example.com")
        let honest = PushSample.server("https://ntfy.example.com", id: UUID())
        let hostileAlerts = PushSample.subscription("alerts", serverID: hostile.id, sortOrder: 0)
        let honestAlerts = PushSample.subscription("alerts", serverID: honest.id, sortOrder: 1)
        let targets = RelayTargets(servers: [hostile, honest], subscriptions: [hostileAlerts, honestAlerts])

        #expect(targets.hashes.count == 2)
        #expect(targets.target(for: Self.alertsHash)?.subscription.id == honestAlerts.id)
        #expect(targets.target(for: Self.alertsHash)?.server.id == honest.id)
    }

    @Test("A different port or scheme is a different hash, so it doesn't match")
    func mismatchedBaseURLDoesNotMatch() {
        let server = PushSample.server("https://ntfy.example.com:8443")
        let targets = RelayTargets(servers: [server], subscriptions: [PushSample.subscription("alerts")])
        #expect(targets.target(for: Self.alertsHash) == nil)
    }

    // THREAT-MODEL I26
    @Test("ntfy.sh and servers that don't use the relay aren't registered")
    func skipsNtfySHAndOptedOut() {
        let ntfySH = PushSample.server("https://ntfy.sh", id: UUID())
        let optedOut = PushSample.server("https://other.example.com", id: UUID(), usesRelay: false)
        let subscriptions = [
            PushSample.subscription("one", serverID: ntfySH.id),
            PushSample.subscription("two", serverID: optedOut.id),
        ]
        let targets = RelayTargets(servers: [ntfySH, optedOut], subscriptions: subscriptions)
        #expect(targets.hashes.isEmpty)
        #expect(targets.targets.isEmpty)
    }

    // THREAT-MODEL I26
    @Test("F-60e4618721: ntfy.sh spelled with :443 or a trailing dot isn't registered, even marked as using the relay (#85)",
          arguments: ["https://ntfy.sh:443", "https://ntfy.sh."])
    func skipsNtfySHSpellings(_ address: String) {
        let ntfySH = PushSample.server(address, id: UUID(), usesRelay: true)
        let targets = RelayTargets(servers: [ntfySH], subscriptions: [PushSample.subscription("one", serverID: ntfySH.id)])
        #expect(targets.hashes.isEmpty)
    }

    // THREAT-MODEL I26
    @Test("A muted topic isn't registered, but a push already sent for it still matches")
    func mutedMatchesButIsNotRegistered() {
        let muted = PushSample.subscription("alerts", isMuted: true)
        let targets = RelayTargets(servers: [PushSample.server()], subscriptions: [muted])
        #expect(targets.hashes.isEmpty)
        #expect(targets.target(for: Self.alertsHash)?.subscription.id == muted.id)
    }

    @Test("A hash nothing produces doesn't match, like the test push's placeholder")
    func unknownHash() {
        let targets = RelayTargets(servers: [PushSample.server()], subscriptions: [PushSample.subscription()])
        #expect(targets.target(for: String(repeating: "0", count: 64)) == nil)
    }

    // THREAT-MODEL I26
    @Test("Hashes follow sidebar order and stop at the relay's limit of 200")
    func capsAtTwoHundred() {
        let subscriptions = (0..<250).reversed().map { PushSample.subscription("topic\($0)", sortOrder: $0) }
        let targets = RelayTargets(servers: [PushSample.server()], subscriptions: subscriptions)
        #expect(targets.hashes.count == RelayTargets.maxHashes)
        #expect(targets.hashes.first == NtfyTopicHash.hash(baseURL: "https://ntfy.example.com", topic: "topic0"))
    }

    // MARK: - Payload

    // THREAT-MODEL I7
    @Test("The relay's payload parses")
    func parsesPayload() {
        let payload = PushPayload(userInfo: PushSample.userInfo(hash: Self.alertsHash))
        #expect(payload == PushPayload(userInfo: ["hash": Self.alertsHash, "poll_id": "abcDEF123456"]))
        #expect(payload?.pollID == "abcDEF123456")
    }

    // THREAT-MODEL I7
    @Test("Anything not shaped like the relay's payload is refused",
          arguments: [
            ["poll_id": "abcDEF123456"],
            ["hash": RelayTargetsTests.alertsHash],
            ["hash": RelayTargetsTests.alertsHash.uppercased(), "poll_id": "abcDEF123456"],
            ["hash": "abc", "poll_id": "abcDEF123456"],
            ["hash": RelayTargetsTests.alertsHash, "poll_id": "short"],
            ["hash": RelayTargetsTests.alertsHash, "poll_id": "abc/../12345"],
          ] as [[String: String]])
    func refusesMalformed(_ userInfo: [String: String]) {
        #expect(PushPayload(userInfo: userInfo) == nil)
    }
}
