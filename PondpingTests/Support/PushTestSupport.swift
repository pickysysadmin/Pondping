//
//  PushTestSupport.swift
//  PondpingTests
//

import Foundation
@testable import Pondping

/// Builders for the push tests (#12).
nonisolated enum PushSample {

    static let serverID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!

    static func server(
        _ baseURL: String = "https://ntfy.example.com",
        id: UUID = PushSample.serverID,
        reportedBaseURL: String? = nil,
        authKind: ServerAuthKind = .none,
        usesRelay: Bool = true
    ) -> ServerSnapshot {
        ServerSnapshot(id: id, baseURL: baseURL, reportedBaseURL: reportedBaseURL, authKind: authKind, usesRelay: usesRelay)
    }

    static func subscription(
        _ topic: String = "alerts",
        id: UUID = UUID(),
        serverID: UUID = PushSample.serverID,
        displayName: String? = nil,
        sortOrder: Int = 0,
        isMuted: Bool = false
    ) -> SubscriptionSnapshot {
        SubscriptionSnapshot(
            id: id,
            serverID: serverID,
            topic: topic,
            customDisplayName: ForeignName(displayName),
            sortOrder: sortOrder,
            lastReadMessageID: nil,
            lastReadAt: nil,
            retentionOverrideDays: nil,
            isMuted: isMuted,
            newestMessageTime: nil,
            createdAt: TestDate.reference
        )
    }

    static func message(
        subscriptionID: UUID,
        id: String = "abcDEF123456",
        title: String? = nil,
        body: String = "Body",
        isMarkdown: Bool = false,
        priority: Int = 3,
        tags: [String] = [],
        actions: [NtfyAction] = [],
        attachment: AttachmentSnapshot? = nil
    ) -> MessageSnapshot {
        MessageSnapshot(
            id: MessageID(subscriptionID: subscriptionID, ntfyID: id),
            sequenceID: id,
            time: TestDate.reference,
            title: title,
            body: body,
            isMarkdown: isMarkdown,
            priority: priority,
            tags: tags,
            click: nil,
            icon: nil,
            actions: actions,
            isRead: false,
            readAt: nil,
            attachment: attachment
        )
    }

    /// A relay payload for a topic on `https://ntfy.example.com`.
    static func userInfo(hash: String, pollID: String = "abcDEF123456") -> [AnyHashable: Any] {
        ["aps": ["mutable-content": 1], "hash": hash, "poll_id": pollID]
    }
}
