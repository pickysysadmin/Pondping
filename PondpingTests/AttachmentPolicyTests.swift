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
        isUserInitiated: Bool = false,
        storage: AttachmentStorage = .unlimited
    ) -> AttachmentDecision {
        AttachmentPolicy.decide(
            attachment,
            hasLocalCopy: hasLocalCopy,
            origin: origin,
            preferences: AttachmentPreferences(policy: policy, sizeLimit: limit),
            topic: UUID(),
            storage: storage,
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
        // The declared size plus 10% (#48).
        let expected = AttachmentDecision.download(allowsExpensiveNetwork: true, maxBytes: 990_000_000)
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
        (.unlimited, 900_000_000, true),
        // No Limit stops at the hard ceiling (#48).
        (.unlimited, 1_000_000_000, true),
        (.unlimited, 1_000_000_001, false),
    ])
    func sizeLimit(limit: AttachmentSizeLimit, size: Int64, downloads: Bool) {
        let decision = decide(attachment(size: size), limit: limit)
        if downloads {
            let cap = limit.bytes ?? AttachmentPolicy.hardCeiling
            #expect(decision == .download(allowsExpensiveNetwork: true, maxBytes: cap))
        } else {
            #expect(decision == .skip(.overSizeLimit))
        }
    }

    @Test("An unknown size downloads, with the cap passed on for the fetch to enforce")
    func unknownSize() {
        #expect(decide(attachment(size: nil), limit: .mb5) == .download(allowsExpensiveNetwork: true, maxBytes: 5_000_000))
    }

    // MARK: Security audit, #48

    @Test("F-e6931625cc: a tapped download is capped near its declared size, or at the ceiling", arguments: [
        // A file that says 20 KB and streams forever stops at 20 KB + 1 MB.
        (Int64?(20_000), Int64(1_020_000)),
        (Int64?(0), Int64(1_000_000)),
        (Int64?(50_000_000), Int64(55_000_000)),
        (nil, AttachmentPolicy.hardCeiling),
        (-1, AttachmentPolicy.hardCeiling),
        (999_999_999, AttachmentPolicy.hardCeiling),
        (5_000_000_000, AttachmentPolicy.hardCeiling),
        (.max, AttachmentPolicy.hardCeiling),
    ] as [(Int64?, Int64)])
    func f_e6931625cc_tapLimit(declared: Int64?, cap: Int64) {
        let decision = decide(attachment(size: declared), policy: .never, origin: .external(host: "cdn.example"), isUserInitiated: true)
        #expect(decision == .download(allowsExpensiveNetwork: true, maxBytes: cap))
    }

    @Test("F-e6931625cc: No Limit still has the ceiling, for a file of unknown size")
    func f_e6931625cc_unlimitedHasCeiling() {
        #expect(decide(attachment(size: nil), limit: .unlimited)
            == .download(allowsExpensiveNetwork: true, maxBytes: AttachmentPolicy.hardCeiling))
    }

    @Test("F-e6931625cc: the shared download session has a total timeout, not just an idle one")
    func f_e6931625cc_resourceTimeout() {
        let configuration = AttachmentFetcher.sharedSession.configuration
        #expect(configuration.timeoutIntervalForResource == AttachmentFetcher.resourceTimeout)
        #expect(AttachmentFetcher.resourceTimeout <= 30 * 60)
    }

    @Test("F-e6931625cc: an oversized tap says why, without blaming the reader's limit")
    func f_e6931625cc_tapMessage() {
        let tapped = AttachmentDownloader.describe(AttachmentFetchError.overSizeLimit, isUserInitiated: true)
        #expect(tapped.contains("message said"))
        #expect(AttachmentDownloader.describe(AttachmentFetchError.overSizeLimit) == "It's larger than your download limit, or than the room left for attachments.")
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

    // THREAT-MODEL I14
    @Test("An external link waits for a tap")
    func external() {
        #expect(decide(attachment(), origin: .external(host: "cdn.example")) == .skip(.external(host: "cdn.example")))
    }

    // THREAT-MODEL I14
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

    // THREAT-MODEL I14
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

    // THREAT-MODEL I14, I15
    @Test("F-454885ee7b: only ntfy's file route on the server's origin is the server's own file", arguments: [
        "https://ntfy.example.com/private/publish?message=hi",
        "https://ntfy.example.com/private/send?message=hi",
        "https://ntfy.example.com/private/trigger",
        "https://ntfy.example.com/private",
        "https://ntfy.example.com/v1/account",
        "https://ntfy.example.com/",
        "https://ntfy.example.com",
        "https://ntfy.example.com/file/",
        "https://ntfy.example.com/file/a.png?x=1",
        "https://ntfy.example.com/file/a.png?",
        "https://ntfy.example.com/file/a.png#top",
        "https://ntfy.example.com/file/a/b.png",
        "https://ntfy.example.com/file/..",
        "https://ntfy.example.com/file/%2E%2E",
        "https://ntfy.example.com/file/..%2Fprivate%2Fpublish",
        "https://ntfy.example.com/FILE/a.png",
        "https://ntfy.example.com/x/file/a.png",
        "https://ntfy.example.com//file/a.png",
        "https://user:pw@ntfy.example.com/file/a.png",
    ])
    func f_454885ee7b_onlyTheFileRouteIsTheServers(url: String) throws {
        let origin = AttachmentOrigin.of(try #require(URL(string: url)), serverAddresses: ["https://ntfy.example.com"])
        #expect(origin == .external(host: "ntfy.example.com"))
        // So it waits for a tap.
        #expect(decide(attachment(url: url), origin: origin) == .skip(.external(host: "ntfy.example.com")))
    }

    @Test("F-454885ee7b: a redirect is still judged by origin alone, whatever the path")
    func f_454885ee7b_redirectsCompareOrigins() throws {
        let origin = try #require(URL(string: "https://ntfy.example.com/file/a.png"))
        #expect(SameOriginRedirect.allows(URL(string: "https://ntfy.example.com/cdn/a.png?sig=1"), from: origin))
        #expect(!SameOriginRedirect.allows(URL(string: "https://cdn.example/file/a.png"), from: origin))
    }

    // THREAT-MODEL I14
    @Test("A server with a port, and the base-url it reports, both count")
    func portsAndReportedBaseURL() throws {
        let onPort = try #require(URL(string: "https://ntfy.pond.example:8443/file/a.png"))
        #expect(AttachmentOrigin.of(onPort, serverAddresses: ["https://ntfy.pond.example:8443"]) == .server)

        let lan = try #require(URL(string: "http://192.168.1.5/file/a.png"))
        #expect(AttachmentOrigin.of(lan, serverAddresses: ["http://192.168.1.5:80"]) == .server)

        let reported = try #require(URL(string: "https://ntfy.example.com/file/a.png"))
        #expect(AttachmentOrigin.of(reported, serverAddresses: ["http://10.0.0.2", "https://ntfy.example.com"]) == .server)
    }

    // THREAT-MODEL G5
    @Test("X-28eae8b5fc, X-8557839191: an external host is shown with its escapes, not decoded (#98)", arguments: [
        ("https://nas.local%0A%0A.evil.example/a.png", "nas.local%0A%0A.evil.example"),
        ("https://nas.local%20.evil.example/a.png", "nas.local%20.evil.example"),
        ("https://a%E2%80%AEb.evil.example/a.png", "a%E2%80%AEb.evil.example"),
        ("https://xn--bcher-kva.example/a.png", "xn--bcher-kva.example"),
        ("https://b\u{FC}cher.example/a.png", "xn--bcher-kva.example"),
        ("https://CDN.example:8443/a.png", "cdn.example:8443"),
    ])
    func x_28eae8b5fc_externalHostKeepsEscapes(url: String, shown: String) throws {
        let origin = AttachmentOrigin.of(try #require(URL(string: url)), serverAddresses: ["https://ntfy.example.com"])
        #expect(origin == .external(host: shown))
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
        let queued = AttachmentDecision.download(allowsExpensiveNetwork: true, maxBytes: AttachmentPolicy.hardCeiling)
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
