//
//  ExtensionMemoryTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The extension's memory report (#24) and the APNs environment that a
/// Release build measured on a device depends on.
@Suite("Extension memory")
struct ExtensionMemoryTests {

    @Test("A report survives the App Group suite, and a missing or garbled one reads as none")
    func reportRoundTrip() throws {
        let storage = InMemorySettingsStore()
        #expect(ExtensionMemoryReport.load(from: storage) == nil)

        let report = ExtensionMemoryReport(
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            steps: [.init(name: "launch", footprint: 2_300_000), .init(name: "done", footprint: 4_100_000)],
            peak: 4_500_000,
            outcome: "rewritten"
        )
        report.save(to: storage)
        #expect(ExtensionMemoryReport.load(from: storage) == report)

        storage.setString("not json", forKey: ExtensionMemoryReport.key)
        #expect(ExtensionMemoryReport.load(from: storage) == nil)
    }

    @Test("Sizes show in megabytes with one decimal")
    func megabytes() {
        #expect(ExtensionMemoryReport.megabytes(4_404_019) == "4.2 MB")
    }

    @Test("A probe records its steps in order and ends with the process's peak")
    func probe() throws {
        let probe = MemoryProbe()
        probe.mark("launch")
        probe.mark("store")
        let report = try #require(probe.finish(outcome: "rewritten"))
        #expect(report.steps.map(\.name) == ["launch", "store", "done"])
        #expect(report.steps.allSatisfy { $0.footprint > 0 })
        #expect(report.peak >= report.steps.map(\.footprint).max()!)
        #expect(report.outcome == "rewritten")
    }

    @Test("The push handler reports each step it gets through")
    func handlerCheckpoints() async throws {
        let store = SwiftDataStore(modelContainer: try PondpingSchema.container(.inMemory), alerted: nil, now: { TestDate.storeNow })
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        _ = try await store.addSubscription(topic: "alerts", serverID: server.id)
        let steps = Recorder()
        let handler = PushHandler(
            subscriptions: store,
            messages: store,
            credentials: EphemeralCredentialStore(),
            fetchMessage: { _, _, id, topic in NtfyMessage(id: id, time: TestDate.reference, topic: topic, message: "hi") },
            removeFiles: { _ in },
            quietenGeneric: {},
            emojiTable: [:],
            checkpoint: { steps.record($0) }
        )
        _ = await handler.handle(userInfo: PushSample.userInfo(hash: RelayTargetsTests.alertsHash))
        #expect(steps.values == ["lookup", "keychain", "fetch", "upsert", "badge"])
    }

    // MARK: - APNs environment from the provisioning profile

    /// A profile's shape: binary CMS bytes around a plain XML plist.
    private func profile(_ entitlements: String) -> Data {
        var data = Data([0x30, 0x82, 0x4E, 0x00, 0x06, 0x09])
        data.append(Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Name</key><string>Pondping</string>
        <key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>
        """.utf8))
        data.append(Data([0xA0, 0x82, 0x0D, 0x00]))
        return data
    }

    @Test("A development profile means sandbox tokens, a distribution one production")
    func profileEnvironment() {
        typealias Environment = RelayRegistration.Environment
        let development = profile("<key>aps-environment</key><string>development</string>")
        let production = profile("<key>aps-environment</key><string>production</string>")
        #expect(Environment.environment(inProfile: development, key: "aps-environment") == .sandbox)
        #expect(Environment.environment(inProfile: production, key: "aps-environment") == .production)
    }

    @Test("The Mac's key is read on the Mac, and anything unclear decides nothing")
    func profileEnvironmentFallbacks() {
        typealias Environment = RelayRegistration.Environment
        let mac = profile("<key>com.apple.developer.aps-environment</key><string>development</string>")
        #expect(Environment.environment(inProfile: mac, key: "com.apple.developer.aps-environment") == .sandbox)
        #expect(Environment.environment(inProfile: mac, key: "aps-environment") == nil)
        #expect(Environment.environment(inProfile: profile("<key>aps-environment</key><string>other</string>"), key: "aps-environment") == nil)
        #expect(Environment.environment(inProfile: Data("not a profile".utf8), key: "aps-environment") == nil)
    }
}
