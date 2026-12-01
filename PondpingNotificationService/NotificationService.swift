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
        current.withLock { $0 = delivery }
        guard let payload = PushPayload(userInfo: request.content.userInfo) else {
            Self.log.notice("Not a relay payload; leaving it as sent")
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
        guard let container = try? PondpingSchema.container(.appGroup) else {
            log.error("Couldn't open the shared store")
            return
        }
        let store = SwiftDataStore(modelContainer: container)
        let credentials = KeychainCredentialStore()
        let session = makeSession()

        let preferences = ExtensionPreferences.appGroup()
        let handler = PushHandler(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            fetchMessage: { server, login, id, topic in
                try await NtfyClient(server: server, credentials: login, session: session)
                    .message(id: id, topic: topic)
            },
            pushCheckHash: preferences?.pendingPushCheckHash,
            criticalAlerts: await criticalAlertGate(preferences)
        )
        let outcome = await handler.handle(payload)
        let rewritten: PushNotificationContent
        let message: MessageSnapshot
        let server: ServerSnapshot
        switch outcome {
        case .rewritten(let content, let stored, let from):
            (rewritten, message, server) = (content, stored, from)
        case .generic(let reason):
            log.notice("Leaving the generic text: \(String(describing: reason), privacy: .public)")
            return
        case .pushCheck(let hash):
            // The app, if it's in front, hears this through the store-change
            // signal and reads the arrival back (#13).
            preferences?.recordPushCheckArrival(hash)
            delivery.update(PushCheckNotice.apply)
            StoreChangeSignal.post()
            return
        }
        // Before the content goes back, or the buttons wouldn't be there yet
        // when the notification is drawn (#13).
        await NotificationActions.register(rewritten.category)
        delivery.update { rewritten.apply(to: $0) }
        // The app's panes reload, if it's running, to show what was stored.
        StoreChangeSignal.post()

        guard !Task.isCancelled, let files = AttachmentFiles.appGroup() else { return }
        let loader = PushAttachmentLoader(
            files: files,
            fetcher: AttachmentFetcher(session: session),
            credentials: credentials,
            messages: store,
            preferences: ExtensionPreferences.appGroup()?.attachmentPreferences ?? AttachmentPreferences()
        )
        guard let file = await loader.load(message, server: server),
              let copy = PushAttachmentLoader.notificationCopy(of: file),
              let attachment = try? UNNotificationAttachment(identifier: "image", url: copy)
        else { return }
        delivery.update { $0.attachments = [attachment] }
        StoreChangeSignal.post()
    }

    /// What `CriticalAlerts` needs from this device (#15). Without the build
    /// flag, or with no topic opted in, it doesn't even ask the system: the
    /// answer is `.off` either way.
    private static func criticalAlertGate(_ preferences: ExtensionPreferences?) async -> CriticalAlerts.Gate {
        guard CriticalAlerts.isEnabledInBuild,
              let topics = preferences?.criticalAlertTopics, !topics.isEmpty
        else { return .off }
        let setting = await UNUserNotificationCenter.current().notificationSettings().criticalAlertSetting
        return CriticalAlerts.Gate(
            isEnabledInBuild: true,
            optedInSubscriptionIDs: topics,
            isAllowedBySystem: setting == .enabled
        )
    }

    /// Ephemeral, so nothing is cached on disk, with timeouts that fit the
    /// extension's budget. One session for the message and the image.
    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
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

    init(original: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        self.best = original
        self.handler = handler
    }

    func start(_ operation: @escaping @Sendable () async -> Void) {
        let task = Task { await operation() }
        lock.withLock { work = task }
    }

    func update(_ edit: (UNMutableNotificationContent) -> Void) {
        lock.withLock {
            guard handler != nil, let copy = best.mutableCopy() as? UNMutableNotificationContent else { return }
            edit(copy)
            best = copy
        }
    }

    func finish() {
        let (handler, content) = lock.withLock {
            defer { self.handler = nil }
            return (self.handler, best)
        }
        if handler != nil { MemoryFootprint.record() }
        handler?(content)
    }

    func expire() {
        lock.withLock { work }?.cancel()
        finish()
    }
}

/// The extension's memory, logged once per notification (#17).
///
/// iOS ends an extension that goes past about 24 MB, and it does so silently:
/// the reader just gets the relay's generic text. This is the number that
/// limit is measured against (`phys_footprint`, what jetsam counts), with the
/// process's peak, so a release can be checked on a device from Console
/// (subsystem `ca.pickysysadmin.Pondping.NotificationService`, category
/// `memory`) without attaching Instruments. Only the numbers are logged.
nonisolated enum MemoryFootprint {

    private static let logger = Logger(subsystem: "ca.pickysysadmin.Pondping.NotificationService", category: "memory")

    static func record() {
        guard let (current, peak) = read() else { return }
        logger.notice("Footprint \(megabytes(current), privacy: .public) MB, peak \(megabytes(peak), privacy: .public) MB")
    }

    /// The footprint now and at its peak, in bytes.
    static func read() -> (current: UInt64, peak: UInt64)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (info.phys_footprint, UInt64(max(info.ledger_phys_footprint_peak, 0)))
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }
}
