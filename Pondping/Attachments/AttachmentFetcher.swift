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
    /// A redirect off the server, refused because the request carried the
    /// reader's credentials.
    case redirectRefused
    /// Offline test runs, which must never reach the network.
    case offline
    case transport(String)
}

/// Downloads one attachment to a temporary file.
nonisolated protocol AttachmentFetching: Sendable {
    /// - Parameters:
    ///   - credentials: sent only when the file is on the reader's own server.
    ///     A redirect anywhere else is then refused, so the `Authorization`
    ///     header can't follow it.
    ///   - maxBytes: enforced while reading, as well as against
    ///     `Content-Length`.
    /// - Returns: a temporary file the caller moves into place.
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?
    ) async throws -> URL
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

    /// Ephemeral: no cookies or cache shared with anything else, so an
    /// external host learns nothing about the reader beyond the request, the
    /// same rule as action buttons (#7).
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
        return URLSession(configuration: configuration)
    }()

    static let resourceTimeout: TimeInterval = 30 * 60

    init(session: URLSession = AttachmentFetcher.sharedSession) {
        self.session = session
    }

    private static let chunkSize = 256 * 1024

    @concurrent
    func fetch(
        _ url: URL,
        credentials: NtfyCredentials?,
        allowsExpensiveNetwork: Bool,
        maxBytes: Int64?
    ) async throws -> URL {
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetwork
        request.allowsConstrainedNetworkAccess = allowsExpensiveNetwork
        request.setValue(NtfyClient.userAgent, forHTTPHeaderField: "User-Agent")
        if let credentials {
            request.setValue(credentials.authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        let redirects = RedirectPolicy(allowsOtherHosts: credentials == nil, origin: url)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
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

        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "attachment-\(UUID().uuidString)", directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil) else {
            throw AttachmentFetchError.transport("Couldn't create a temporary file.")
        }
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: temporary) } }

        let handle = try FileHandle(forWritingTo: temporary)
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
        keep = true
        return temporary
    }

    private static func translate(_ error: URLError) -> any Error {
        if error.code == .cancelled { return CancellationError() }
        // Set when the request was refused for being on an expensive or
        // constrained path, which is what Wi-Fi only asked for.
        if error.networkUnavailableReason != nil { return AttachmentFetchError.waitingForWiFi }
        return AttachmentFetchError.transport(error.localizedDescription)
    }
}

/// Follows redirects on the file's own scheme, host and port only, when the
/// request carries credentials. URLSession would otherwise send the
/// `Authorization` header on to wherever the server pointed. Adapted from
/// Pondscroll's `SameHostRedirectPolicy`.
nonisolated private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {

    let allowsOtherHosts: Bool
    let origin: URL

    init(allowsOtherHosts: Bool, origin: URL) {
        self.allowsOtherHosts = allowsOtherHosts
        self.origin = origin
    }

    /// The completion-handler spelling, as in Pondscroll: the `async` form
    /// crashed SILGen emitting its Objective-C thunk.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard !allowsOtherHosts else {
            completionHandler(request)
            return
        }
        guard let url = request.url,
              AttachmentOrigin.of(url, serverAddresses: [origin.absoluteString]) == .server else {
            // Refusing hands the 3xx back, which `fetch` reports.
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// For offline test runs. Fails every fetch, so nothing reaches the network.
nonisolated struct OfflineAttachmentFetcher: AttachmentFetching {
    func fetch(_ url: URL, credentials: NtfyCredentials?, allowsExpensiveNetwork: Bool, maxBytes: Int64?) async throws -> URL {
        throw AttachmentFetchError.offline
    }
}
