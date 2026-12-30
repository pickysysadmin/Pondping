//
//  BoundedRead.swift
//  Pondping
//

import Foundation
import os

/// What `boundedData(for:limit:overflow:)` does with a body longer than its
/// limit.
nonisolated enum BodyOverflow: Sendable {
    /// Stop reading and throw `URLError(.dataLengthExceedsMaximum)`. For a
    /// response that has to arrive whole to mean anything: one message, the
    /// server's config.
    case fail
    /// Stop reading and hand back the first `limit` bytes, marked truncated.
    /// For a poll, whose complete lines are still good messages, and for a
    /// body nobody reads, where only the status matters.
    case truncate
}

nonisolated extension URLSession {

    /// A response body read into memory, but never more than `limit` bytes
    /// of it (#48).
    ///
    /// `data(for:)` buffers whatever the server sends. A hostile or broken
    /// server, a publisher's `http` action URL, or someone on the path to an
    /// `http` LAN server could send hundreds of megabytes, and the request's
    /// timeout only counts idle time, so a steady trickle never times out.
    /// That got the Notification Service Extension killed past its memory
    /// limit, and the app killed by jetsam during catch-up, before its other
    /// servers were polled. Every request that reads a body into memory goes
    /// through here instead; `stream` and `AttachmentFetcher` count their own
    /// bytes, since they don't keep the whole body.
    ///
    /// A data task with a task-specific delegate, not `bytes(for:)`: the
    /// delegate gets the body in the chunks the network delivered, where
    /// `AsyncBytes` hands it over a byte at a time. That cost about 12 µs a
    /// byte in a Debug build, over three minutes for a 16 MB poll.
    ///
    /// A poll doesn't come through here any more (#114): `withBoundedChunks`
    /// has the same limits without keeping the body.
    ///
    /// A declared `Content-Length` over the limit is refused before reading
    /// when `overflow` is `.fail`. It's only a hint, so the bytes are counted
    /// as they arrive too. Stopping early cancels the task, so the rest of
    /// the body is never downloaded.
    ///
    /// - Parameter checkResponse: runs on the headers, before any of the body
    ///   is read. Whatever it throws is rethrown, so a refused status isn't
    ///   reported as an oversized error page, and the page isn't downloaded.
    /// - Parameter followsRedirect: asked before each redirect. False hands
    ///   the 3xx back as the response. The reader is the task's delegate, so
    ///   a redirect rule has to live here rather than on the session (#50).
    ///   Nil, the default, follows only on the request's own origin
    ///   (`SameOriginRedirect`). The default used to follow anywhere, which
    ///   is how `RelayClient` came to send its registrations wherever a relay
    ///   pointed (#69, X-2a4bfee8b0), so a caller now has to ask for more.
    /// - Parameter deadline: the longest the whole exchange may take, by the
    ///   wall clock (#81, F-a865219ce5). The request's timeout counts idle
    ///   time only, and a session's resource timeout defaults to seven days,
    ///   so a server sending a byte every few seconds held a poll, a clear or
    ///   a push check's publish open for as long as it liked, and every
    ///   server queued behind it waited too. Required, so no caller can
    ///   forget it; a session-wide `timeoutIntervalForResource` wasn't enough
    ///   on its own, since `NtfyClient` shares its session with the stream,
    ///   which has to stay open. Past the deadline the task is cancelled and
    ///   the read ends as it would at `limit`: `.truncate` hands back what
    ///   arrived, if the headers did, and anything else throws
    ///   `URLError(.timedOut)`.
    func boundedData(
        for request: URLRequest,
        limit: Int,
        overflow: BodyOverflow,
        deadline: Duration,
        followsRedirect: (@Sendable (URLRequest) -> Bool)? = nil,
        checkResponse: @escaping @Sendable (URLResponse) throws -> Void = { _ in }
    ) async throws -> (data: Data, response: URLResponse, isTruncated: Bool) {
        let first = request.url
        let reader = BoundedBodyReader(
            limit: limit,
            overflow: overflow,
            followsRedirect: followsRedirect ?? { redirect in
                first.map { SameOriginRedirect.allows(redirect.url, from: $0) } ?? false
            },
            checkResponse: checkResponse
        )
        // network-rule: this is the bounded read; the reader stops at `limit`.
        let task = dataTask(with: request)
        task.delegate = reader
        let timer = Task {
            try await Task.sleep(for: deadline)
            reader.expire(task)
            task.cancel()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// `boundedData` for a body worked on as it arrives (#114): `body` gets
    /// the response and pulls the chunks, and the download pauses while it
    /// has `BoundedChunkReader.pauseAt` bytes waiting. A poll used to sit in
    /// memory whole, up to 16 MB and several times that once decoded, so only
    /// one server could be polled at a time.
    ///
    /// The limits are `boundedData`'s with `.truncate`: at `limit` bytes, or
    /// at `deadline` once the headers are in, the chunks end and `isTruncated`
    /// is set. What arrived before that is still handed over. A deadline
    /// before the headers throws `URLError(.timedOut)`. The deadline is the
    /// wall clock's, so it counts the time `body` takes too.
    ///
    /// The task is cancelled when `body` returns or throws, so a caller that
    /// has seen enough just returns.
    func withBoundedChunks<T: Sendable>(
        for request: URLRequest,
        limit: Int,
        deadline: Duration,
        followsRedirect: @escaping @Sendable (URLRequest) -> Bool,
        checkResponse: @escaping @Sendable (URLResponse) throws -> Void,
        body: @Sendable (URLResponse, BoundedChunkReader) async throws -> T
    ) async throws -> T {
        // network-rule: the reader stops at `limit`, and holds no more than it's asked for.
        let task = dataTask(with: request)
        let reader = BoundedChunkReader(
            task: task, limit: limit, followsRedirect: followsRedirect, checkResponse: checkResponse
        )
        task.delegate = reader
        let timer = Task {
            try await Task.sleep(for: deadline)
            reader.expire()
        }
        defer {
            timer.cancel()
            task.cancel()
        }
        task.resume()
        return try await body(try await reader.response(), reader)
    }
}

/// Thrown by a `checkResponse` whose error depends on the refusal's body: the
/// start of it is read before the exchange fails (#145).
///
/// Every other refusal still fails on its headers, with the body unread. The
/// deadline and the redirect rule are the request's own, and `limit` replaces
/// its body limit, so a refusal never costs more than a small answer.
nonisolated struct RefusedResponse: Error {
    /// The most of the body read.
    let limit: Int
    /// What to throw, from as much of the body as arrived. It may be empty or
    /// cut off anywhere.
    let error: @Sendable (Data) -> any Error
}

/// How many pieces of memory-hungry work run at once, app-wide (#114).
///
/// **Never hold it while waiting for a server.** Then a few servers that stall
/// would use it up, and everyone else would queue behind them, which is what
/// lanes are for avoiding. Polls hold it to decode and store what has already
/// arrived, so a wait here is only ever for this device.
nonisolated final class WorkLimit: Sendable {

    private struct State {
        var free: Int
        var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ limit: Int) {
        state = OSAllocatedUnfairLock(uncheckedState: State(free: limit))
    }

    /// Runs `work` when there's room, first come first served. Throws
    /// `CancellationError` if cancelled while waiting.
    func run<T>(_ work: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await work()
    }

    private func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Checked under the lock `onCancel` takes, so a cancel either
                // shows here or finds the waiter.
                let result: Result<Void, any Error>? = state.withLockUnchecked { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.free > 0 {
                        state.free -= 1
                        return .success(())
                    }
                    state.waiting.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLockUnchecked { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0).continuation }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    private func release() {
        // Handed straight to the next, so a newcomer can't slip in front.
        let next = state.withLockUnchecked { state in
            if state.waiting.isEmpty {
                state.free += 1
                return nil as CheckedContinuation<Void, any Error>?
            }
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}

/// The delegate behind `withBoundedChunks`. One consumer pulls with `next()`.
nonisolated final class BoundedChunkReader: NSObject, URLSessionDataDelegate, Sendable {

    /// Bytes waiting for the consumer at which the download is paused, until
    /// the consumer takes them. URLSession still hands over what was on its
    /// way: about 3 MB at most, measured from a server on the same Mac (#114).
    ///
    /// A paused task's idle timeout keeps running (measured on macOS 27.3,
    /// whatever the docs for `suspend()` say), so a consumer that takes longer
    /// than the request's timeout over one batch fails the read.
    static let pauseAt = 256 << 10

    private enum End {
        case complete, truncated
        case failed(any Error)
    }

    private struct State {
        /// Set instead of `response` when the body only explains a refusal.
        var refusal: (response: RefusedResponse, body: Data)?
        var response: URLResponse?
        var waiting: [Data] = []
        var waitingBytes = 0
        var received = 0
        var isPaused = false
        /// Set once. The chunks waiting are still handed over first.
        var end: End?
        var responseContinuation: CheckedContinuation<URLResponse, any Error>?
        var chunkContinuation: CheckedContinuation<Data?, any Error>?
    }

    private let task: URLSessionDataTask
    private let limit: Int
    private let followsRedirect: @Sendable (URLRequest) -> Bool
    private let checkResponse: @Sendable (URLResponse) throws -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    fileprivate init(
        task: URLSessionDataTask,
        limit: Int,
        followsRedirect: @escaping @Sendable (URLRequest) -> Bool,
        checkResponse: @escaping @Sendable (URLResponse) throws -> Void
    ) {
        self.task = task
        self.limit = limit
        self.followsRedirect = followsRedirect
        self.checkResponse = checkResponse
    }

    // MARK: The consumer's side

    /// Whether the body was cut at the limit or the deadline. Final once
    /// `next()` has returned nil.
    var isTruncated: Bool {
        state.withLock { if case .truncated = $0.end { true } else { false } }
    }

    fileprivate func response() async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<URLResponse, any Error>? = state.withLock { state in
                    if let response = state.response { return .success(response) }
                    if case .failed(let error) = state.end { return .failure(error) }
                    state.responseContinuation = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            finish(.failed(CancellationError()))
        }
    }

    /// The next piece of the body, or nil at its end. Throws what ended the
    /// download early, once the pieces before that have been taken.
    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Data?, any Error>? = state.withLock { state in
                    if !state.waiting.isEmpty {
                        // All of them at once: taking the first of many small
                        // ones moves the rest each time.
                        // Appended whole: `joined()` copies a byte at a time in
                        // a Debug build.
                        var chunk = state.waiting[0]
                        for piece in state.waiting.dropFirst() { chunk.append(piece) }
                        state.waiting.removeAll()
                        state.waitingBytes = 0
                        if state.isPaused {
                            state.isPaused = false
                            task.resume()
                        }
                        return .success(chunk)
                    }
                    switch state.end {
                    case .complete, .truncated: return .success(nil)
                    case .failed(let error): return .failure(error)
                    case nil:
                        state.chunkContinuation = continuation
                        return nil
                    }
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            finish(.failed(CancellationError()))
        }
    }

    /// The deadline passed. Without a response there's no status to act on.
    fileprivate func expire() {
        if let error = refusalError() { return finish(.failed(error)) }
        let hasResponse = state.withLock { $0.response != nil }
        finish(hasResponse ? .truncated : .failed(URLError(.timedOut)))
    }

    /// What a refused response fails with, from what has arrived of its body.
    private func refusalError() -> (any Error)? {
        state.withLock { $0.refusal }.map { $0.response.error($0.body) }
    }

    /// Ends the body, once: what follows (the cancellation of a cut-off read,
    /// for one) changes nothing.
    private func finish(_ end: End) {
        let (response, chunk) = state.withLock { state in
            guard state.end == nil else {
                return (nil as CheckedContinuation<URLResponse, any Error>?, nil as CheckedContinuation<Data?, any Error>?)
            }
            state.end = end
            defer {
                state.responseContinuation = nil
                state.chunkContinuation = nil
            }
            return (state.responseContinuation, state.chunkContinuation)
        }
        if case .complete = end {} else { task.cancel() }
        switch end {
        case .failed(let error):
            response?.resume(throwing: error)
            chunk?.resume(throwing: error)
        case .complete, .truncated:
            response?.resume(throwing: URLError(.badServerResponse))
            chunk?.resume(returning: nil)
        }
    }

    // MARK: The session's side

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(followsRedirect(request) ? request : nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try checkResponse(response)
        } catch let refusal as RefusedResponse {
            state.withLock { $0.refusal = (refusal, Data()) }
            return completionHandler(.allow)
        } catch {
            finish(.failed(error))
            completionHandler(.cancel)
            return
        }
        let continuation = state.withLock { state in
            state.response = response
            defer { state.responseContinuation = nil }
            return state.responseContinuation
        }
        continuation?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isRefusalRead: Bool? = state.withLock { state in
            guard var refusal = state.refusal else { return nil }
            defer { state.refusal = refusal }
            return refusal.body.appendUp(to: refusal.response.limit, data)
        }
        if let isFull = isRefusalRead {
            if isFull, let error = refusalError() { finish(.failed(error)) }
            return
        }
        // Resumed outside the lock, with what fitted.
        let (continuation, kept, isOver) = state.withLock { state in
            guard state.end == nil else { return (nil as CheckedContinuation<Data?, any Error>?, Data(), false) }
            let room = limit - state.received
            let kept = data.count > room ? data.prefix(room) : data
            state.received += kept.count
            let isOver = data.count > room
            guard !kept.isEmpty else { return (nil, kept, isOver) }
            if let continuation = state.chunkContinuation {
                state.chunkContinuation = nil
                return (continuation, kept, isOver)
            }
            state.waiting.append(kept)
            state.waitingBytes += kept.count
            if state.waitingBytes >= Self.pauseAt, !state.isPaused {
                state.isPaused = true
                dataTask.suspend()
            }
            return (nil, kept, isOver)
        }
        continuation?.resume(returning: kept)
        if isOver { finish(.truncated) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish((refusalError() ?? error).map(End.failed) ?? .complete)
    }
}

/// The delegate behind `boundedData`: collects the body up to the limit and
/// resumes the caller exactly once, whichever callback finishes first.
nonisolated private final class BoundedBodyReader: NSObject, URLSessionDataDelegate, Sendable {

    typealias Result = (data: Data, response: URLResponse, isTruncated: Bool)

    private struct State {
        var continuation: CheckedContinuation<Result, any Error>?
        var response: URLResponse?
        var body = Data()
        /// Set when the body only explains a refusal.
        var refusal: RefusedResponse?
    }

    private let limit: Int
    private let overflow: BodyOverflow
    private let followsRedirect: @Sendable (URLRequest) -> Bool
    private let checkResponse: @Sendable (URLResponse) throws -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        limit: Int,
        overflow: BodyOverflow,
        followsRedirect: @escaping @Sendable (URLRequest) -> Bool,
        checkResponse: @escaping @Sendable (URLResponse) throws -> Void
    ) {
        self.limit = limit
        self.overflow = overflow
        self.followsRedirect = followsRedirect
        self.checkResponse = checkResponse
    }

    /// The completion-handler spelling, as in `SameOriginRedirectPolicy`.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(followsRedirect(request) ? request : nil)
    }

    func start(_ continuation: CheckedContinuation<Result, any Error>) {
        state.withLock { $0.continuation = continuation }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try checkResponse(response)
            if overflow == .fail, response.expectedContentLength > Int64(limit) {
                throw URLError(.dataLengthExceedsMaximum)
            }
        } catch let refusal as RefusedResponse {
            state.withLock { $0.refusal = refusal }
            return completionHandler(.allow)
        } catch {
            finish(.failure(error))
            completionHandler(.cancel)
            return
        }
        state.withLock {
            $0.response = response
            // Content-Length is -1 when unknown, and only a hint. Reserving no
            // more than the limit, and no more than 64 KB on a guess, keeps a
            // lying header from allocating the whole limit up front.
            let expected = response.expectedContentLength
            $0.body.reserveCapacity(expected > 0 ? Int(min(expected, Int64(limit))) : min(limit, 64 * 1024))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let outcome: Swift.Result<Result, any Error>? = state.withLock { state in
            guard state.continuation != nil else { return nil }
            if let refusal = state.refusal {
                return state.body.appendUp(to: refusal.limit, data) ? .failure(refusal.error(state.body)) : nil
            }
            let room = limit - state.body.count
            if data.count <= room {
                state.body.append(data)
                return nil
            }
            switch overflow {
            case .fail:
                return .failure(URLError(.dataLengthExceedsMaximum))
            case .truncate:
                state.body.append(data.prefix(room))
                return .success((state.body, state.response ?? dataTask.response ?? URLResponse(), true))
            }
        }
        if let outcome {
            finish(outcome)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let refused = state.withLock({ state in state.refusal.map { $0.error(state.body) } }) {
            finish(.failure(refused))
            return
        }
        if let error {
            finish(.failure(error))
            return
        }
        let result = state.withLock { state -> Swift.Result<Result, any Error> in
            guard let response = state.response ?? task.response else {
                return .failure(URLError(.badServerResponse))
            }
            return .success((state.body, response, false))
        }
        finish(result)
    }

    /// The deadline passed (#81). Ends the read the way `limit` would: a
    /// `.truncate` read whose headers arrived keeps what it has, since its
    /// caller wants the status or the complete lines so far, and anything
    /// else times out. The caller cancels the task afterwards.
    func expire(_ task: URLSessionTask) {
        let outcome = state.withLock { state -> Swift.Result<Result, any Error>? in
            guard state.continuation != nil else { return nil }
            if let refusal = state.refusal { return .failure(refusal.error(state.body)) }
            if overflow == .truncate, let response = state.response ?? task.response {
                return .success((state.body, response, true))
            }
            return .failure(URLError(.timedOut))
        }
        if let outcome { finish(outcome) }
    }

    /// Resumes the caller, once. Later calls (the cancellation that follows a
    /// cut-off read, for one) find no continuation and do nothing.
    private func finish(_ result: Swift.Result<Result, any Error>) {
        let continuation = state.withLock { state in
            defer {
                state.continuation = nil
                state.body = Data()
            }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}

nonisolated private extension Data {
    /// Appends what fits under `limit`. True once it's full.
    mutating func appendUp(to limit: Int, _ data: Data) -> Bool {
        append(data.prefix(Swift.max(0, limit - count)))
        return count >= limit
    }
}
