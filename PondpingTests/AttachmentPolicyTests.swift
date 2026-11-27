//
//  AttachmentPolicyTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The download policy decisions (#10's second acceptance criterion).
@MainActor
@Suite("Attachment policy")
struct AttachmentPolicyTests {

    private let now = TestDate.reference

    private func attachment(
        size: Int64? = 1_000,
        expires: Date? = TestDate.reference.addingTimeInterval(3_600),
        url: String = "https://ntfy.example.com/file/abc.png"
    ) -> AttachmentSnapshot {
        AttachmentSnapshot(name: "abc.png", type: "image/png", size: size, expires: expires, url: url, localPath: nil)
    }

    private func decide(
        _ attachment: AttachmentSnapshot,
        policy: AttachmentDownloadPolicy = .always,
        limit: AttachmentSizeLimit = .mb15,
        origin: AttachmentOrigin = .server,
        hasLocalCopy: Bool = false,
        isUserInitiated: Bool = false
    ) -> AttachmentDecision {
        AttachmentPolicy.decide(
            attachment,
            hasLocalCopy: hasLocalCopy,
            origin: origin,
            preferences: AttachmentPreferences(policy: policy, sizeLimit: limit),
            now: now,
            isUserInitiated: isUserInitiated
        )
    }

    // MARK: Policy

    @Test("Always downloads on any network, up to the limit")
    func always() {
        #expect(decide(attachment()) == .download(allowsExpensiveNetwork: true, maxBytes: 15_000_000))
    }

    @Test("Wi-Fi only downloads, but not on an expensive network")
    func wifiOnly() {
        #expect(decide(attachment(), policy: .wifiOnly) == .download(allowsExpensiveNetwork: false, maxBytes: 15_000_000))
    }

    @Test("Never downloads nothing by itself")
    func never() {
        #expect(decide(attachment(), policy: .never) == .skip(.policyIsNever))
    }

    @Test("A tap downloads whatever the policy, the limit and the host")
    func userInitiated() {
        let big = attachment(size: 900_000_000)
        let expected = AttachmentDecision.download(allowsExpensiveNetwork: true, maxBytes: nil)
        #expect(decide(big, policy: .never, isUserInitiated: true) == expected)
        #expect(decide(big, policy: .wifiOnly, limit: .mb5, isUserInitiated: true) == expected)
        #expect(decide(big, origin: .external(host: "cdn.example"), isUserInitiated: true) == expected)
    }

    // MARK: Size

    @Test("A known size over the limit is skipped; at the limit it downloads", arguments: [
        (AttachmentSizeLimit.mb5, Int64(5_000_001), false),
        (.mb5, 5_000_000, true),
        (.mb15, 15_000_001, false),
        (.mb50, 49_000_000, true),
        (.unlimited, 4_000_000_000, true),
    ])
    func sizeLimit(limit: AttachmentSizeLimit, size: Int64, downloads: Bool) {
        let decision = decide(attachment(size: size), limit: limit)
        if downloads {
            #expect(decision == .download(allowsExpensiveNetwork: true, maxBytes: limit.bytes))
        } else {
            #expect(decision == .skip(.overSizeLimit))
        }
    }

    @Test("An unknown size downloads, with the cap passed on for the fetch to enforce")
    func unknownSize() {
        #expect(decide(attachment(size: nil), limit: .mb5) == .download(allowsExpensiveNetwork: true, maxBytes: 5_000_000))
    }

    // MARK: Expiry and local copies

    @Test("An expired server copy isn't fetched, even on a tap")
    func expired() {
        let gone = attachment(expires: now.addingTimeInterval(-1))
        #expect(decide(gone) == .skip(.expired))
        #expect(decide(gone, isUserInitiated: true) == .skip(.expired))
        #expect(decide(attachment(expires: now)) == .skip(.expired), "expiry is inclusive")
    }

    @Test("An attachment with no expiry never expires")
    func noExpiry() {
        #expect(!AttachmentPolicy.isExpired(attachment(expires: nil), now: .distantFuture))
    }

    @Test("A local copy wins over everything, expiry included")
    func localCopy() {
        let gone = attachment(expires: now.addingTimeInterval(-86_400))
        #expect(decide(gone, hasLocalCopy: true) == .skip(.alreadyDownloaded))
        #expect(decide(gone, hasLocalCopy: true, isUserInitiated: true) == .skip(.alreadyDownloaded))
    }

    // MARK: Origin

    @Test("An external link waits for a tap")
    func external() {
        #expect(decide(attachment(), origin: .external(host: "cdn.example")) == .skip(.external(host: "cdn.example")))
    }

    @Test("The server's own files are recognised", arguments: [
        "https://ntfy.example.com/file/a.png",
        "https://NTFY.example.com/file/a.png",
        "https://ntfy.example.com:443/file/a.png",
        "https://ntfy.example.com./file/a.png",
    ])
    func serverOrigin(url: String) throws {
        let origin = AttachmentOrigin.of(try #require(URL(string: url)), serverAddresses: ["https://ntfy.example.com"])
        #expect(origin == .server)
    }

    @Test("Anything else is external", arguments: [
        "https://files.ntfy.example.com/a.png",
        "https://ntfy.example.com:8443/a.png",
        "http://ntfy.example.com/a.png",
        "https://example.com/ntfy.example.com/a.png",
    ])
    func externalOrigin(url: String) throws {
        let origin = AttachmentOrigin.of(try #require(URL(string: url)), serverAddresses: ["https://ntfy.example.com"])
        #expect(origin != .server)
    }

    @Test("A server with a port, and the base-url it reports, both count")
    func portsAndReportedBaseURL() throws {
        let onPort = try #require(URL(string: "https://ntfy.pond.example:8443/file/a.png"))
        #expect(AttachmentOrigin.of(onPort, serverAddresses: ["https://ntfy.pond.example:8443"]) == .server)

        let lan = try #require(URL(string: "http://192.168.1.5/file/a.png"))
        #expect(AttachmentOrigin.of(lan, serverAddresses: ["http://192.168.1.5:80"]) == .server)

        let reported = try #require(URL(string: "https://ntfy.example.com/file/a.png"))
        #expect(AttachmentOrigin.of(reported, serverAddresses: ["http://10.0.0.2", "https://ntfy.example.com"]) == .server)
    }

    // MARK: Display state

    private let file = URL(filePath: "/tmp/a.png")

    @Test("A local copy shows whatever the server says, and only a missing one says Expired")
    func displayState() {
        let skip = AttachmentDecision.skip(.expired)
        #expect(AttachmentState.resolve(localFile: file, activity: nil, isExpired: true, decision: skip, canDownload: true) == .local(file))
        #expect(AttachmentState.resolve(localFile: nil, activity: nil, isExpired: true, decision: skip, canDownload: true) == .expired)
        #expect(AttachmentState.resolve(localFile: nil, activity: .failed("x"), isExpired: true, decision: skip, canDownload: true) == .expired)
    }

    @Test("Activity and the policy's reason show when there's no local copy")
    func displayStateActivity() {
        let queued = AttachmentDecision.download(allowsExpensiveNetwork: true, maxBytes: nil)
        func state(_ activity: AttachmentDownloader.Activity?, _ decision: AttachmentDecision = queued) -> AttachmentState {
            AttachmentState.resolve(localFile: nil, activity: activity, isExpired: false, decision: decision, canDownload: true)
        }
        #expect(state(.downloading) == .downloading)
        #expect(state(.waitingForWiFi) == .waitingForWiFi)
        #expect(state(.failed("The server answered 500.")) == .failed("The server answered 500."))
        #expect(state(nil) == .available(nil))
        #expect(state(nil, .skip(.external(host: "cdn.example"))) == .available(.external(host: "cdn.example")))
        #expect(state(nil, .skip(.policyIsNever)) == .available(.policyIsNever))
    }

    @Test("Download buttons appear where a tap can help")
    func downloadButtons() {
        #expect(AttachmentSection.downloadTitle(for: .local(file)) == nil)
        #expect(AttachmentSection.downloadTitle(for: .expired) == nil)
        #expect(AttachmentSection.downloadTitle(for: .downloading) == nil)
        #expect(AttachmentSection.downloadTitle(for: .failed("x")) == "Try Again")
        #expect(AttachmentSection.downloadTitle(for: .available(.external(host: "cdn.example"))) == "Download")
        #expect(AttachmentSection.downloadTitle(for: .waitingForWiFi) == "Download")
    }

    // MARK: Settings

    @Test("The defaults are Always and 15 MB, and both persist")
    func settingsPersist() {
        let storage = InMemorySettingsStore()
        let settings = AppSettings(storage: storage)
        #expect(settings.attachmentPreferences == AttachmentPreferences(policy: .always, sizeLimit: .mb15))

        settings.attachmentPolicy = .wifiOnly
        settings.attachmentSizeLimit = .mb50
        let reloaded = AppSettings(storage: storage)
        #expect(reloaded.attachmentPreferences == AttachmentPreferences(policy: .wifiOnly, sizeLimit: .mb50))
    }
}
