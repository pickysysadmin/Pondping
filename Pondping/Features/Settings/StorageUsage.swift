//
//  StorageUsage.swift
//  Pondping
//

import Foundation

/// One row of Settings' "Usage by Topic" (#11).
///
/// Messages are a count, not bytes. They share one SwiftData file, which has
/// no per-topic size, and a message is a few hundred bytes, so attachments
/// are what fills a device. Those are measured from each topic's folder.
nonisolated struct TopicStorageUsage: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let host: String
    let messageCount: Int
    let attachmentBytes: Int64

    /// "12 messages, 3.4 MB", or only the count when nothing is downloaded.
    var summary: String {
        let messages = messageCount == 1 ? "1 message" : "\(messageCount) messages"
        guard attachmentBytes > 0 else { return messages }
        return "\(messages), \(attachmentBytes.formatted(.byteCount(style: .file)))"
    }

    /// `host` as the page draws it: a port that wraps stays whole (#134).
    /// Everything else uses `host`.
    var drawnHost: String { WebOrigin.breakingBeforePort(host) }

    /// The whole row, for VoiceOver, with the address as it is.
    var spokenLabel: String { "\(title), \(host), \(summary)" }

    /// In sidebar order: servers as the store lists them, then topics.
    static func load(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        files: AttachmentFiles?
    ) async -> [TopicStorageUsage] {
        guard let servers = try? await subscriptions.servers(),
              let topics = try? await subscriptions.subscriptions(),
              let counts = try? await messages.messageCounts() else { return [] }
        let bytes = await files?.sizeBySubscription() ?? [:]
        var hostByServer: [UUID: String] = [:]
        var order: [UUID: Int] = [:]
        for (index, server) in servers.enumerated() {
            hostByServer[server.id] = (try? NtfyServerURL(server.baseURL))?.displayName ?? server.baseURL
            order[server.id] = index
        }
        let sorted = topics.sorted { lhs, rhs in
            let left = order[lhs.serverID] ?? Int.max
            let right = order[rhs.serverID] ?? Int.max
            return left == right ? lhs.sortOrder < rhs.sortOrder : left < right
        }
        return sorted.map { topic in
            TopicStorageUsage(
                id: topic.id,
                title: topic.displayName,
                host: hostByServer[topic.serverID] ?? "",
                messageCount: counts[topic.id] ?? 0,
                attachmentBytes: bytes[topic.id] ?? 0
            )
        }
    }
}
