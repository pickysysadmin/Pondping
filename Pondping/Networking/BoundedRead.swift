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
}

/// The delegate behind `boundedData`: collects the body up to the limit and
/// resumes the caller exactly once, whichever callback finishes first.
nonisolated private final class BoundedBodyReader: NSObject, URLSessionDataDelegate, Sendable {

    typealias Result = (data: Data, response: URLResponse, isTruncated: Bool)

    private struct State {
        var continuation: CheckedContinuation<Result, any Error>?
        var response: URLResponse?
        var body = Data()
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
