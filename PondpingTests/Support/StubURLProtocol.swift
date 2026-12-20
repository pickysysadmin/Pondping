//
//  StubURLProtocol.swift
//  PondpingTests
//

import Foundation

/// A canned HTTP exchange returned by the stub.
///
/// Adapted from Pondscroll (#3). Pondping adds `chunks` and `failure`, so a
/// test can play a stream line by line and then drop the connection partway
/// through, which is what `NtfySubscription` has to survive.
nonisolated struct StubExchange: Sendable {
    var status: Int = 200
    var headers: [String: String] = [:]
    /// Delivered one `didLoad` at a time, in order.
    var chunks: [Data] = []
    /// After the chunks, fail the load with this instead of finishing it.
    var failure: URLError.Code?
    /// Answer with `status` (a 3xx) and this `Location`, through the
    /// protocol's redirect callback, so the session's redirect delegate is
    /// asked as it would be on the network (#50).
    var redirect: URL?
    /// After the chunks, neither finish nor fail: the connection stays open
    /// until the task is cancelled, like a server trickling a byte at a time
    /// that never trips the idle timeout (#81).
    var holdsOpen = false

    static func ok(_ body: Data) -> StubExchange { StubExchange(chunks: [body]) }
    static func ok(_ text: String) -> StubExchange { .ok(Data(text.utf8)) }
    static func status(_ code: Int, _ text: String = "") -> StubExchange {
        StubExchange(status: code, chunks: [Data(text.utf8)])
    }
    static func redirect(to url: URL, status: Int = 302) -> StubExchange {
        StubExchange(status: status, headers: ["Location": url.absoluteString], redirect: url)
    }
    static func stream(_ lines: [Data], then failure: URLError.Code? = nil) -> StubExchange {
        StubExchange(headers: ["Content-Type": "application/x-ndjson; charset=utf-8"], chunks: lines, failure: failure)
    }
}

/// A request as the stub saw it.
nonisolated struct RecordedRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    /// Wi-Fi only sets both of these false (#10).
    var allowsExpensiveNetworkAccess = true
    var allowsConstrainedNetworkAccess = true
    /// The request body. `URLSession` hands a protocol a stream rather than
    /// `httpBody`, so it's read out here (#12's relay tests).
    var body: Data?

    var path: String { url.path }
    var authorization: String? { headers["Authorization"] }

    func queryValue(_ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == name }?.value
    }
}

/// Intercepts every request made through a session configured with it, so the
/// client can be driven end to end without a server.
///
/// The state is static because `URLSession` creates `URLProtocol` instances,
/// leaving no way to inject anything. That's why `PondpingTests` is serial in
/// the test plan, and suites using the stub are `.serialized` as well.
///
/// Static state also outlives a test. A subscription a test cancelled can
/// still send one more request after the test ends, because the tests replace
/// the reconnect wait with one that takes no time (#6, #59). Without a guard
/// that request reaches whichever handler the next test installed, and lands
/// in its `requests`. So each session is stamped with the generation current
/// when it was made, `reset()` starts a new one, and a request from an older
/// session gets a 502 that is neither recorded nor handed to the handler
/// (#60). Every suite that uses the stub calls `reset()` in its `init` and
/// makes its sessions after that, so each test starts a generation of its own.
/// The counter moves in `reset()`, not `install`, so a session a test made
/// before installing a handler is still served.
nonisolated final class StubURLProtocol: URLProtocol, @unchecked Sendable {

    typealias Handler = @Sendable (RecordedRequest) -> StubExchange

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var recorded: [RecordedRequest] = []
    nonisolated(unsafe) private static var generation = 0

    /// Carries a session's generation to `startLoading`. A `URLProtocol` can't
    /// see which session a request came from, but it does get the
    /// configuration's additional headers. Left out of `RecordedRequest`, so
    /// tests that check headers never see it.
    static let generationHeader = "X-Stub-Generation"

    /// A session that routes everything through this stub, stamped with the
    /// current generation.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.httpAdditionalHeaders = [generationHeader: String(lock.withLock { generation })]
        return URLSession(configuration: configuration)
    }

    static func install(_ handler: @escaping Handler) {
        lock.withLock {
            self.handler = handler
            recorded = []
        }
    }

    /// Serves the given exchanges in order, repeating the last one once exhausted.
    static func installSequence(_ exchanges: [StubExchange]) {
        let counter = LockedCounter()
        install { _ in exchanges[min(counter.next(), exchanges.count - 1)] }
    }

    /// Clears the handler and the recorded requests, and retires every
    /// session made so far.
    static func reset() {
        lock.withLock {
            generation += 1
            handler = nil
            recorded = []
        }
    }

    static var requests: [RecordedRequest] {
        lock.withLock { recorded }
    }

    // MARK: URLProtocol

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var headers = request.allHTTPHeaderFields ?? [:]
        let sessionGeneration = headers.removeValue(forKey: Self.generationHeader).flatMap(Int.init)
        let recordedRequest = RecordedRequest(
            url: request.url!,
            method: request.httpMethod ?? "GET",
            headers: headers,
            allowsExpensiveNetworkAccess: request.allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: request.allowsConstrainedNetworkAccess,
            body: request.httpBody ?? request.httpBodyStream.map(Self.read)
        )

        let exchange = Self.lock.withLock { () -> StubExchange in
            if let sessionGeneration, sessionGeneration != Self.generation {
                return .status(502, "session from an earlier test")
            }
            Self.recorded.append(recordedRequest)
            return Self.handler?(recordedRequest) ?? .status(500, "no handler installed")
        }

        let response = HTTPURLResponse(
            url: recordedRequest.url,
            statusCode: exchange.status,
            httpVersion: "HTTP/1.1",
            headerFields: exchange.headers
        )!
        if let target = exchange.redirect {
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A delegate that refuses gets the 3xx as the response, and the
            // session waits for this load to deliver it, as CFNetwork does.
            // One that follows has moved to a new load, and ignores these.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in exchange.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        if exchange.holdsOpen {
            return
        }
        if let failure = exchange.failure {
            // Wait before dropping. If the failure follows `didLoad` at once,
            // `URLSession.bytes` can throw before the consumer has read what
            // was already delivered, and the lines vanish. On a real socket
            // the drop comes well after the bytes, so without the pause the
            // stub tests a race the network never presents.
            Thread.sleep(forTimeInterval: 0.1)
            client?.urlProtocol(self, didFailWithError: URLError(failure))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// A call counter a `@Sendable` stub handler can close over. The handler runs
/// on a `URLSession` loader thread and the test asserts on another, so it
/// needs a lock.
nonisolated final class LockedCounter: @unchecked Sendable {

    private let lock = NSLock()
    private var value = 0

    /// The current count, then one more. Zero-based.
    func next() -> Int {
        lock.withLock {
            defer { value += 1 }
            return value
        }
    }

    var count: Int { lock.withLock { value } }
}
