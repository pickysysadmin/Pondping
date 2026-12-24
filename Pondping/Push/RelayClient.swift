//
//  RelayClient.swift
//  Pondping
//

import Foundation

/// The body of `PUT /v1/registrations` (the relay's `docs/API.md`).
///
/// This is everything the relay learns from the app: an APNs token, which
/// platform and APNs environment it's for, and topic hashes. No server
/// address, topic name or credential leaves the device this way (#20).
nonisolated struct RelayRegistration: Sendable, Equatable, Encodable {

    nonisolated enum Platform: String, Sendable, Encodable {
        case ios
        case macos

        /// iPadOS registers as `ios`, as the relay expects.
        static var current: Platform {
            #if os(macOS)
            .macos
            #else
            .ios
            #endif
        }
    }

    /// Picks the APNs host on the relay's side.
    nonisolated enum Environment: String, Sendable, Encodable {
        case sandbox
        case production

        /// Sending a token to the wrong host fails with `BadDeviceToken`, and
        /// the relay deletes it. The token's environment follows how the app
        /// was *signed*, not how it was compiled: a Release build run from
        /// Xcode is development-signed and gets sandbox tokens (#24 measures
        /// the extension in exactly that build). So the embedded provisioning
        /// profile decides. App Store and TestFlight builds carry none, and
        /// fall back to production; so does anything the profile can't settle.
        static let current: Environment = profileEnvironment(Bundle.main) ?? {
            #if DEBUG
            .sandbox
            #else
            .production
            #endif
        }()

        /// The `aps-environment` in the bundle's embedded profile, if it has
        /// one. The profile is a signed CMS envelope around a plain XML plist,
        /// so the plist is cut out of it rather than verifying the signature:
        /// this only picks an APNs host, and a wrong pick fails closed.
        static func profileEnvironment(_ bundle: Bundle) -> Environment? {
            #if os(macOS)
            let url = bundle.bundleURL.appending(path: "Contents/embedded.provisionprofile")
            let key = "com.apple.developer.aps-environment"
            #else
            let url = bundle.bundleURL.appending(path: "embedded.mobileprovision")
            let key = "aps-environment"
            #endif
            // network-rule: the embedded provisioning profile, a file in the app bundle.
            guard let data = try? Data(contentsOf: url) else { return nil }
            return environment(inProfile: data, key: key)
        }

        static func environment(inProfile data: Data, key: String) -> Environment? {
            guard let start = data.range(of: Data("<?xml".utf8)),
                  let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
                  let plist = try? PropertyListSerialization.propertyList(
                      from: data[start.lowerBound..<end.upperBound], format: nil
                  ) as? [String: Any],
                  let entitlements = plist["Entitlements"] as? [String: Any],
                  let value = entitlements[key] as? String
            else { return nil }
            switch value {
            case "development": return .sandbox
            case "production": return .production
            default: return nil
            }
        }
    }

    let token: String
    let platform: Platform
    let env: Environment
    let hashes: [String]
}

nonisolated enum RelayError: Error, Equatable {
    /// `429`. `retryAfter` is the relay's `Retry-After`, in seconds.
    case rateLimited(retryAfter: TimeInterval?)
    /// `503 over_capacity`: the relay's daily registration budget is spent
    /// (Relay#10, Relay#16). Nothing changed on the relay, and a registration
    /// it already holds keeps getting pushes. `retryAfter` is the seconds
    /// until 00:00 UTC, when the budget resets, so retrying within the
    /// session only spends requests (#37).
    case overCapacity(retryAfter: TimeInterval?)
    /// Any other `5xx`, including `503 unavailable` and a `503` with no JSON
    /// body from a proxy. Worth retrying.
    case unavailable(status: Int)
    /// Any other `4xx`. The relay says to treat these as a bug, so they're
    /// shown and not retried. `code` is its `error` field.
    case rejected(status: Int, code: String?)
    case transport(String)
    case invalidRelayURL

    var isRetryable: Bool {
        switch self {
        case .rateLimited, .unavailable, .transport: true
        case .overCapacity, .rejected, .invalidRelayURL: false
        }
    }
}

/// Talks to the Pondping relay's registration API (#12, Relay#2).
nonisolated struct RelayClient: Sendable {

    /// The production relay. It's served only here, never on
    /// `*.workers.dev`, because ntfy admins hard-code it in
    /// `upstream-base-url` (#20).
    static let defaultURL = URL(string: "https://pondping-relay.pickysysadmin.ca")!

    let baseURL: URL
    let session: URLSession

    init(baseURL: URL, session: URLSession = RelayClient.session) {
        self.baseURL = baseURL
        self.session = session
    }

    /// The longest one relay request may take (#81). The session's 20 s
    /// only counts idle time, and its resource timeout is the default seven
    /// days, so a relay trickling its answer held a registration, and the
    /// push check waiting on it, for as long as it liked.
    static let deadline: Duration = .seconds(30)

    /// Ephemeral, so the relay gets no cookie or cache that could tie one
    /// registration to the next beyond the token itself.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        return .keepingNothing(configuration)
    }()

    /// Sent on every relay request in place of the system's own. Left unset,
    /// CFNetwork adds the device's preferred languages and region, which the
    /// relay has no use for and which is one more thing to tell devices apart
    /// by (#73, X-bbb6344baa): `User-Agent` is meant to be the only header
    /// that says anything about the device (I26). `*` is the same everywhere
    /// and asks for nothing.
    static let acceptLanguage = "*"

    /// Replaces the device's whole set of hashes. An empty set unregisters.
    func register(_ registration: RelayRegistration) async throws(RelayError) {
        try await send("PUT", body: registration)
    }

    func unregister(token: String) async throws(RelayError) {
        struct Body: Encodable { let token: String }
        try await send("DELETE", body: Body(token: token))
    }

    /// `Retry-After` in seconds, or nil when it isn't a finite number of zero
    /// or more (#46). `TimeInterval.init` reads `nan`, `inf` and `-1e30` too,
    /// and the relay, or anyone in front of it, controls the header: a NaN
    /// or a huge negative value used to reach `Duration.seconds`, which traps,
    /// and crashed the app at every launch. An HTTP date isn't read either;
    /// the relay sends seconds.
    static func retryAfter(_ header: String?) -> TimeInterval? {
        guard let value = header.flatMap(TimeInterval.init), value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Checks that a relay URL is something the user can be allowed to save:
    /// `https`, or `http` for a relay on the developer's own machine, with a
    /// host and no query.
    static func normalizedURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              // origin-rule: only checks that there is one
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil
        else { return nil }
        components.scheme = scheme
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }

    /// The relay's `error` when it's shaped like one of its codes, such as
    /// `invalid_hash`, otherwise nil (#98, X-18a55dc14a). Settings shows it in
    /// the app's own sentence, so free text would let a relay write
    /// instructions to the reader there.
    static func errorCode(_ error: String?) -> String? {
        guard let error, (1...40).contains(error.utf8.count), error.utf8.allSatisfy({ byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F  // 0-9, a-z, _
        }) else { return nil }
        return error
    }

    /// The most of a relay response read into memory (#48).
    static let bodyLimit = 64 << 10

    private func send(_ method: String, body: some Encodable) async throws(RelayError) {
        var request = URLRequest(url: baseURL.appending(path: "v1/registrations"))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(NtfyClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw .transport(error.localizedDescription)
        }

        let data: Data
        let response: URLResponse
        do {
            // Only the error code is read from the body, and the relay's
            // bodies are a few dozen bytes. A longer one is cut short, fails
            // to decode, and is handled by its status alone (#48).
            //
            // Redirects stay on the relay's origin (#69, X-2a4bfee8b0). These
            // requests go out with no tap, and a 307 or 308 resends the
            // method and body, so following anywhere let a relay aim the
            // device's PUT and DELETE at any host, a LAN one included.
            let origin = baseURL
            (data, response, _) = try await session.boundedData(
                for: request, limit: Self.bodyLimit, overflow: .truncate, deadline: Self.deadline,
                followsRedirect: { SameOriginRedirect.allows($0.url, from: origin) }
            )
        } catch {
            throw .transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw .transport("Not an HTTP response") }
        let retryAfter = Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        let code = Self.errorCode(try? JSONDecoder().decode(RelayErrorBody.self, from: data).error)
        switch http.statusCode {
        case 200..<300:
            return
        case 429:
            throw .rateLimited(retryAfter: retryAfter)
        // The relay has two `503` codes, so this branches on the body, not
        // the status: only `over_capacity` means "not before tomorrow" (#37).
        case 503 where code == "over_capacity":
            throw .overCapacity(retryAfter: retryAfter)
        case 500...:
            throw .unavailable(status: http.statusCode)
        default:
            throw .rejected(status: http.statusCode, code: code)
        }
    }
}

/// The relay's error shape. Clients branch on `error`, never on `message`.
nonisolated private struct RelayErrorBody: Decodable {
    let error: String
}

nonisolated extension Data {
    /// An APNs device token as the relay wants it: lowercase hex.
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
