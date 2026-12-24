//
//  AttachmentFetcher.swift
//  Pondping
//

import Foundation

nonisolated enum AttachmentFetchError: Error, Equatable {
    /// Bigger than the cap: by `Content-Length`, or by the bytes that arrived.
    case overSizeLimit
    /// The request needed a cellular or Low Data Mode connection, and the
    /// policy is Wi-Fi only. Not a failure: the next sweep tries again.
    case waitingForWiFi
    /// 404 or 410: the server's copy has gone, usually because it expired.
    case gone
    case httpFailure(status: Int)
    /// A redirect off the file's scheme, host and port, refused because the
    /// request carried the reader's credentials, or because nobody tapped
    /// for it (#50).
    case redirectRefused
    /// Offline test runs, which must never reach the network.
    case offline
    case transport(String)
}

/// Downloads one attachment to a file the caller chose.
nonisolated protocol AttachmentFetching: Sendable {
    /// - Parameters:
    ///   - credentials: sent only when the file is on the reader's own server.
    ///   - followsRedirectsOffOrigin: true only for a reader's tap that sends
    ///     no credentials. Otherwise a redirect off the file's scheme, host and
    ///     port is refused (`SameOriginRedirect`): credentials can't follow
    ///     it, and an automatic download, allowed because the file was on the
    ///     server's origin, can't end up somewhere else (#50). Ignored when
    ///     `credentials` is set.
    ///   - maxBytes: enforced while reading, as well as against
    ///     `Content-Length`.
    ///   - destination: where the bytes go
    ///     (`AttachmentTemporaryFiles.newFile()`). **The caller deletes it,
    ///     whether this throws or not** (#101): a returned URL could be lost
    ///     on the way back, and the file with it.
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?,
        to destination: URL
    ) async throws
}

/// The real thing, over `URLSession`.
///
/// Streams to disk in chunks rather than buffering the file, because the
/// Notification Service Extension (#12) has a memory limit of tens of
/// megabytes, and a 50 MB attachment in a `Data` would get it killed.
/// `URLSession.download` would also write to disk, but couldn't stop at the
/// cap until the whole file had arrived.
nonisolated struct AttachmentFetcher: AttachmentFetching {

    let session: URLSession

    /// No cookies and no cache, so an external host learns nothing about the
    /// reader beyond the request, the same rule as action buttons (#7, #73).
    /// Ephemeral alone isn't that (#82, F-09f65ca46c): an ephemeral session
    /// keeps its own in-memory cookie store and cache for as long as it
    /// lives, and this one lives for the whole app run. A host's `Set-Cookie`
    /// came back on every later download from it, from any message, topic or
    /// server, and a cookie set for a parent domain rode along with
    /// credentialed downloads from the reader's server under it. A
    /// `user:password@` from a URL or a redirect was kept too (#97).
    ///
    /// The request timeout only counts idle time, and the default resource
    /// timeout is seven days, so a server trickling bytes kept a download
    /// going for as long as it liked (#48). Thirty minutes fits
    /// `AttachmentPolicy.hardCeiling` at about 5 Mbit/s. The extension
    /// passes its own, much shorter session.
    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = resourceTimeout
        return .keepingNothing(configuration)
    }()

    static let resourceTimeout: TimeInterval = 30 * 60

    /// Sent in place of the system's own, as on relay requests (#73). Left
    /// unset, CFNetwork adds the device's preferred languages and region, and
    /// a tapped download goes to a host the publisher chose, or wherever it
    /// redirects (#126, F-b6845ad9a4).
    static let acceptLanguage = "*"

    init(session: URLSession = AttachmentFetcher.sharedSession) {
        self.session = session
    }

    private static let chunkSize = 256 * 1024

    @concurrent
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?,
        to destination: URL
    ) async throws {
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetwork
        request.allowsConstrainedNetworkAccess = allowsExpensiveNetwork
        request.setValue(NtfyClient.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        if let credentials {
            request.setValue(credentials.authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        let redirects = Self.redirectPolicy(for: url, credentials: credentials, followsRedirectsOffOrigin: followsRedirectsOffOrigin)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            // network-rule: streams to disk, stopped at `maxBytes` (#48), redirects per #50.
            (bytes, response) = try await session.bytes(for: request, delegate: redirects)
        } catch let error as URLError {
            throw Self.translate(error)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: break
        case 300..<400: throw AttachmentFetchError.redirectRefused
        case 404, 410: throw AttachmentFetchError.gone
        default: throw AttachmentFetchError.httpFailure(status: status)
        }
        // A declared length over the cap is refused before reading. Only a
        // hint: an unknown length is -1, and a server can lie, so the loop
        // below counts too.
        if let maxBytes, response.expectedContentLength > maxBytes {
            throw AttachmentFetchError.overSizeLimit
        }

        guard FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil) else {
            throw AttachmentFetchError.transport("Couldn't create a temporary file.")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var buffer: [UInt8] = []
        buffer.reserveCapacity(Self.chunkSize)
        var total: Int64 = 0
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count == Self.chunkSize {
                    total += Int64(buffer.count)
                    if let maxBytes, total > maxBytes { throw AttachmentFetchError.overSizeLimit }
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        } catch let error as URLError {
            throw Self.translate(error)
        }
        total += Int64(buffer.count)
        if let maxBytes, total > maxBytes { throw AttachmentFetchError.overSizeLimit }
        try handle.write(contentsOf: buffer)
    }

    /// Credentials win over the flag, so a caller can't send them off the
    /// server by asking for redirects (#50).
    static func redirectPolicy(
        for url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool
    ) -> SameOriginRedirectPolicy {
        SameOriginRedirectPolicy(origin: url, isEnforced: credentials != nil || !followsRedirectsOffOrigin)
    }

    private static func translate(_ error: URLError) -> any Error {
        if error.code == .cancelled { return CancellationError() }
        // Set when the request was refused for being on an expensive or
        // constrained path, which is what Wi-Fi only asked for.
        if error.networkUnavailableReason != nil { return AttachmentFetchError.waitingForWiFi }
        return AttachmentFetchError.transport(error.localizedDescription)
    }
}

/// For offline test runs. Fails every fetch, so nothing reaches the network.
nonisolated struct OfflineAttachmentFetcher: AttachmentFetching {
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        followsRedirectsOffOrigin: Bool,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?,
        to destination: URL
    ) async throws {
        throw AttachmentFetchError.offline
    }
}
