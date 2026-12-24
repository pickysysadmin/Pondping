//
//  NotificationService.swift
//  PondpingNotificationService
//

import Foundation
import os
import UserNotifications

/// The Notification Service Extension (#12). Turns the relay's content-blind
/// push (`{hash, poll_id}`) into the real message, fetched from the reader's
/// own server.
///
/// The work is `PushHandler`'s, shared with the app's unit tests. This class
/// only opens the shared store and Keychain, runs it inside the time iOS
/// allows, and hands back whatever it has when that runs out.
///
/// It compiles a handful of the app's files (networking, persistence,
/// attachments and `Push/`), listed in the project as membership exceptions,
/// rather than the whole app. The extension's memory limit is about 24 MB,
/// so it opens one `ModelContainer` and loads nothing of the UI.
nonisolated final class NotificationService: UNNotificationServiceExtension {

    private static let log = Logger(subsystem: "ca.pickysysadmin.Pondping.NotificationService", category: "push")

    /// The whole fetch has to fit inside the roughly 30 seconds the system
    /// gives an extension, with room left to store the message and hand back
    /// the content. A slow server gets the generic text, not a killed process.
    private static let requestTimeout: TimeInterval = 15
    private static let resourceTimeout: TimeInterval = 20

    /// The request in flight. `didReceive` and `serviceExtensionTimeWillExpire`
    /// can come from different threads, so it's behind a lock.
    private let current = OSAllocatedUnfairLock<Delivery?>(initialState: nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let delivery = Delivery(original: request.content, handler: contentHandler)
        delivery.probe.mark("launch")
        current.withLock { $0 = delivery }
        guard let payload = PushPayload(userInfo: request.content.userInfo) else {
            Self.log.notice("Not a relay payload; leaving it as sent")
            delivery.setOutcome("notARelayPayload")
            return delivery.finish()
        }
        delivery.start {
            await Self.rewrite(payload, into: delivery)
            delivery.finish()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        Self.log.notice("Time ran out; delivering what's there")
        current.withLock { $0 }?.expire()
    }

    private static func rewrite(_ payload: PushPayload, into delivery: Delivery) async {
        let probe = delivery.probe
        // What an earlier push left when the system ended the process mid-way
        // (#101). `expire()` doesn't wait for the cancelled download.
        AttachmentTemporaryFiles().removeLeftovers(before: .now.addingTimeInterval(-PushAttachmentLoader.leftoverAge))
        guard let container = try? PondpingSchema.container(.appGroup) else {
            log.error("Couldn't open the shared store")
            delivery.setOutcome("storeUnopened")
            return
        }
        let store = SwiftDataStore(modelContainer: container, alerted: .appGroup())
        probe.mark("store")
        let credentials = KeychainCredentialStore()
        let session = makeSession()
        // The system reuses this process for later pushes, and a session is
        // only sure to be released once it's invalidated (#97).
        defer { session.finishTasksAndInvalidate() }

        let preferences = ExtensionPreferences.appGroup()
        let files = AttachmentFiles.appGroup()
        let handler = PushHandler(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            fetchMessage: { server, login, id, topic in
                try await NtfyClient(server: server, credentials: login, session: session)
                    .message(id: id, topic: topic)
            },
            removeFiles: { files?.remove($0) },
            quietenGeneric: { delivery.update(PushNotificationContent.quieten) },
            alerted: .appGroup(),
            pushCheckHash: preferences?.pendingPushCheckHash,
            criticalAlerts: { await criticalAlertGate(preferences) },
            checkpoint: { probe.mark($0) }
        )
        let outcome = await handler.handle(payload)
        let rewritten: PushNotificationContent
        let message: MessageSnapshot
        let server: ServerSnapshot
        switch outcome {
        case .rewritten(let content, let stored, let from):
            (rewritten, message, server) = (content, stored, from)
        case .generic(let reason):
            // log-rule: `reason` is a GenericReason case.
            log.notice("Leaving the generic text: \(String(describing: reason), privacy: .public)")
            delivery.setOutcome("generic.\(reason)")
            return
        case .pushCheck(let hash):
            // The app, if it's in front, hears this through the store-change
            // signal and reads the arrival back (#13).
            preferences?.recordPushCheckArrival(hash)
            delivery.setOutcome("pushCheck")
            delivery.update(PushCheckNotice.apply)
            StoreChangeSignal.post()
            return
        }
        // Before the content goes back, or the buttons wouldn't be there yet
        // when the notification is drawn (#13).
        await NotificationActions.register(rewritten.category)
        delivery.update { rewritten.apply(to: $0) }
        delivery.setOutcome("rewritten")
        probe.mark("content")
        // The app's panes reload, if it's running, to show what was stored.
        StoreChangeSignal.post()

        guard !Task.isCancelled, let files else { return }
        let loader = PushAttachmentLoader(
            files: files,
            fetcher: AttachmentFetcher(session: session),
            credentials: credentials,
            messages: store,
            preferences: preferences?.attachmentPreferences ?? AttachmentPreferences(),
            retention: preferences?.attachmentRetentionRules ?? RetentionRules()
        )
        // Every type is kept (#33), so the app has it after the server's copy
        // expires. Only an image goes on the notification.
        let loaded = await loader.load(message, server: server, isRepeatedPush: rewritten.isRepeatedPush)
        guard let file = loaded else { return }
        probe.mark("attachment")
        defer { StoreChangeSignal.post() }
        guard let kept = message.attachment, PushAttachmentLoader.showsInNotification(kept) else {
            delivery.setOutcome("rewritten.file")
            return
        }
        // Out of time, the content has already gone back without it.
        guard !Task.isCancelled else { return }
        let isAttached = PushAttachmentLoader.attach(file) { attachment in
            delivery.update { $0.attachments = [attachment] }
        }
        if isAttached { delivery.setOutcome("rewritten.image") }
    }

    /// What `CriticalAlerts` needs from this device (#15). Without the build
    /// flag, or with no topic opted in, it doesn't even ask the system: the
    /// answer is `.off` either way.
    private static func criticalAlertGate(_ preferences: ExtensionPreferences?) async -> CriticalAlerts.Gate {
        guard CriticalAlerts.isEnabledInBuild,
              let preferences, !preferences.criticalAlertTopics.isEmpty
        else { return .off }
        let setting = await UNUserNotificationCenter.current().notificationSettings().criticalAlertSetting
        // Read after the wait, so an opt-out during it counts (#106).
        return CriticalAlerts.Gate(
            isEnabledInBuild: true,
            optedInSubscriptionIDs: preferences.criticalAlertTopics,
            isAllowedBySystem: setting == .enabled
        )
    }

    /// Keeps nothing, in memory or on disk (#97), with timeouts that fit the
    /// extension's budget. One session for the message and the image.
    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return .keepingNothing(configuration)
    }
}

/// One notification on its way through the extension.
///
/// The best content so far is replaced whole, never edited in place: each
/// `update` edits a fresh copy and swaps it in under the lock, so a timeout
/// that hands back `best` while the rewrite is still running gets a complete
/// notification, either the generic one or a rewritten one. The handler is
/// called once, by whichever of `finish` and `expire` comes first.
///
/// `@unchecked` because UserNotifications' types aren't `Sendable`. Every
/// access to them goes through `lock`.
nonisolated private final class Delivery: @unchecked Sendable {

    private let lock = NSLock()
    private var best: UNNotificationContent
    private var handler: ((UNNotificationContent) -> Void)?
    private var work: Task<Void, Never>?
    private var outcome = "started"
    let probe = MemoryProbe()

    init(original: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        self.best = original
        self.handler = handler
    }

    func start(_ operation: @escaping @Sendable () async -> Void) {
        let task = Task { await operation() }
        lock.withLock { work = task }
    }

    /// Whether the edit was made. False once the content has been handed back,
    /// so a caller can clean up what the edit would have used (#101).
    @discardableResult
    func update(_ edit: (UNMutableNotificationContent) -> Void) -> Bool {
        lock.withLock {
            guard handler != nil, let copy = best.mutableCopy() as? UNMutableNotificationContent else { return false }
            edit(copy)
            best = copy
            return true
        }
    }

    func setOutcome(_ outcome: String) {
        lock.withLock { self.outcome = outcome }
    }

    func finish() {
        let (handler, content, outcome) = lock.withLock {
            defer { self.handler = nil }
            return (self.handler, best, self.outcome)
        }
        guard let handler else { return }
        // Before the handler: the system may end the process as soon as it
        // has the content.
        if let report = probe.finish(outcome: outcome),
           let storage = UserDefaultsSettingsStore(suiteName: PondpingSchema.appGroupIdentifier) {
            report.save(to: storage)
        }
        handler(content)
    }

    func expire() {
        setOutcome("expired")
        lock.withLock { work }?.cancel()
        finish()
    }
}
