//
//  ServerLanes.swift
//  Pondping
//

import Foundation

/// A lane for each server (#114): the work under way for it, so that removing
/// the server, or one of its topics, stops that work and nothing else.
///
/// Catch-up, the outboxes and the attachment sweep used to visit servers in
/// turn, each with its own deadline, budget and order, and every way one slow
/// server could hold up another was a new finding (#72, #81, #82, #91, #102,
/// #103). Now each runs one task a server, side by side, so a slow server uses
/// only its own time.
///
/// They also each asked the store before a request whether the reader still
/// had the topic, and anything that forgot to went on talking to a removed
/// server. Here a request runs through `run`, which refuses a closed lane.
/// `SubscriptionManager` closes lanes, right after the store has deleted the
/// row.
///
/// What it deliberately doesn't do is limit how many servers work at once.
/// Servers that never answer would hold every slot. What costs memory or disk
/// is limited where it's spent instead: `WorkLimit` around decoding and
/// storing, and `AttachmentDownloader`'s reservations.
@MainActor
final class ServerLanes {

    private struct Work {
        let topic: UUID?
        let cancel: () -> Void
    }

    private var work: [UUID: [UUID: Work]] = [:]
    /// Never reused, since a server or topic added again gets a new id. Kept
    /// so that work which read its list before the removal, and gets here
    /// after it, is refused too.
    private var closedServers: Set<UUID> = []
    private var closedTopics: Set<UUID> = []

    /// Runs `operation` in a server's lane. Cancelled when the lane or `topic`
    /// is closed, or with the caller. Throws `CancellationError` at once if
    /// it's closed already.
    func run<T: Sendable>(
        _ serverID: UUID, topic: UUID? = nil, _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        guard !isClosed(serverID, topic: topic) else { throw CancellationError() }
        let task = Task { try await operation() }
        let id = UUID()
        work[serverID, default: [:]][id] = Work(topic: topic, cancel: task.cancel)
        defer {
            work[serverID]?[id] = nil
            if work[serverID]?.isEmpty == true { work[serverID] = nil }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Whether the server was removed, or the topic unsubscribed.
    func isClosed(_ serverID: UUID, topic: UUID? = nil) -> Bool {
        closedServers.contains(serverID) || topic.map(closedTopics.contains) ?? false
    }

    /// The server is gone.
    func close(_ serverID: UUID) {
        closedServers.insert(serverID)
        for item in work[serverID]?.values.map(\.self) ?? [] { item.cancel() }
    }

    /// The topic is gone. The server's other work carries on.
    func close(topic: UUID, on serverID: UUID) {
        closedTopics.insert(topic)
        for item in work[serverID]?.values.filter({ $0.topic == topic }) ?? [] { item.cancel() }
    }
}
