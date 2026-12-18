//
//  AppTransportSecurityTests.swift
//  PondpingTests
//

import Foundation
import Testing

/// Pins what `NSAllowsLocalNetworking` lets through, on a real `URLSession`
/// inside the app host, so the bundle's own Info.plist applies (#51).
///
/// The audit read Apple's documentation ("IP addresses using IPv4 or IPv6")
/// as an exemption for every IP literal, public ones included, which would
/// have sent credentials across the internet in cleartext. On OS 27 it isn't:
/// ATS refuses a public literal before connecting, and lets RFC 1918,
/// link-local, loopback and ULA addresses through (but not CGNAT's
/// 100.64.0.0/10). These tests fail if
/// that ever changes, or if `NSAllowsLocalNetworking` gives way to
/// `NSAllowsArbitraryLoads`, either of which would make an app-level check in
/// `NtfyServerURL` necessary. Adding `NSAllowsArbitraryLoads` next to
/// `NSAllowsLocalNetworking` changes nothing, because the system ignores it
/// while the local key is there (checked by breaking it, #45). See
/// `docs/notes/31-ats-local-networking.md`.
///
/// Only targets that fail fast are used: a refused load ends at once with
/// -1022, and loopback port 9 refuses the connection, so nothing leaves the
/// machine. The public literals are documentation ranges that aren't routed,
/// so even an ATS that let them through would contact nobody.
@Suite("App Transport Security")
struct AppTransportSecurityTests {

    private static func error(loading address: String) async -> URLError.Code? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await session.data(from: URL(string: address)!)
            return nil
        } catch let error as URLError {
            return error.code
        } catch {
            return .unknown
        }
    }

    // THREAT-MODEL I25
    @Test(
        "F-810b57c461: plain http to a public IP address is refused by ATS",
        arguments: ["http://203.0.113.5/", "http://198.51.100.5:8080/", "http://[2001:db8::5]/"]
    )
    func publicAddressRefused(address: String) async {
        #expect(await Self.error(loading: address) == .appTransportSecurityRequiresSecureConnection)
    }

    // THREAT-MODEL I25
    @Test("F-810b57c461: plain http to a public hostname is refused by ATS")
    func publicHostnameRefused() async {
        #expect(await Self.error(loading: "http://ntfy.invalid/") == .appTransportSecurityRequiresSecureConnection)
    }

    // THREAT-MODEL I25
    @Test(
        "F-810b57c461: plain http to a loopback address gets past ATS",
        arguments: ["http://127.0.0.1:9/", "http://[::1]:9/"]
    )
    func loopbackAllowed(address: String) async {
        let code = await Self.error(loading: address)
        #expect(code != .appTransportSecurityRequiresSecureConnection)
        #expect(code == .cannotConnectToHost)
    }
}
