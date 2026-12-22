//
//  CriticalAlerts.swift
//  Pondping
//

import Foundation

/// Whether a pushed message becomes a critical alert (#15): one that sounds
/// through the silent switch and every Focus.
///
/// **Read `docs/notes/13-critical-alerts.md` before changing anything here.**
/// Apple grants the entitlement on the strength of what the request promised,
/// and that note holds the promises. In short, every gate below must pass,
/// and any doubt means *not* critical:
///
/// 1. The build has the `CRITICAL_ALERTS` flag, which is only switched on
///    once Apple has granted the entitlement.
/// 2. The reader turned critical alerts on for this topic themselves. It's off
///    by default, and nothing turns it on for them.
/// 3. The topic isn't muted.
/// 4. The system's critical-alert permission is on.
/// 5. The publisher asked for it: `apple.critical` is true, or the message is
///    priority 5 and the publisher didn't say otherwise. An explicit
///    `critical: false` wins over priority 5. ntfy-ios PR 59 calls deciding on
///    priority alone a bug, and so does this.
/// 6. It's the message's first alert on this device, and it isn't read yet
///    (#106). The relay forwards a replayed push, so without this anyone who
///    knew a message's ID could sound it again.
///
/// It lives apart from `PushNotificationContent` so the whole decision is one
/// pure function a unit test can walk through gate by gate. Shared with the
/// extension, so no SwiftUI and no main-actor types.
nonisolated enum CriticalAlerts {

    /// Compile-time, so a build without the entitlement has no path that asks
    /// for critical alerts at all. Turned on in `project.xcproj`'s
    /// `SWIFT_ACTIVE_COMPILATION_CONDITIONS` when Apple grants it (see the
    /// note for the full switch-on list).
    static let isEnabledInBuild: Bool = {
        #if CRITICAL_ALERTS
        true
        #else
        false
        #endif
    }()

    /// Everything about the device and the reader's choices that the decision
    /// needs, gathered by the extension when a push arrives.
    struct Gate: Sendable, Equatable {
        var isEnabledInBuild: Bool
        /// The topics the reader opted in (`ExtensionPreferences`).
        var optedInSubscriptionIDs: Set<UUID>
        /// `UNNotificationSettings.criticalAlertSetting == .enabled`.
        var isAllowedBySystem: Bool

        /// The default, and what a test or a failed read gets: never critical.
        static let off = Gate(isEnabledInBuild: false, optedInSubscriptionIDs: [], isAllowedBySystem: false)
    }

    /// The volume a critical alert plays at, or nil when the message isn't
    /// one. Nil is the safe answer and every gate falls through to it.
    ///
    /// - Parameter isFirstAlert: true only when `AlertedMessages` recorded the
    ///   message just now and the reader hasn't read it.
    static func volume(
        priority: Int,
        apple: NtfyAppleOptions?,
        subscriptionID: UUID,
        isMuted: Bool,
        isFirstAlert: Bool,
        gate: Gate
    ) -> Float? {
        guard gate.isEnabledInBuild,
              gate.optedInSubscriptionIDs.contains(subscriptionID),
              !isMuted,
              isFirstAlert,
              gate.isAllowedBySystem,
              publisherAsks(priority: priority, apple: apple)
        else { return nil }
        return volume(apple?.volume)
    }

    /// The publisher's explicit flag when there is one, otherwise priority 5.
    /// This is what ntfy PR 1908's server does for its own pushes.
    static func publisherAsks(priority: Int, apple: NtfyAppleOptions?) -> Bool {
        if let critical = apple?.critical { return critical }
        return priority >= 5
    }

    /// PR 1908's range is above 0 and at most 1. A volume of 0 would be a
    /// critical alert nobody hears, which defeats the reader's opt-in, so
    /// anything outside the range (or missing, or NaN) plays at full volume.
    static func volume(_ requested: Double?) -> Float {
        guard let requested, requested > 0, requested <= 1 else { return 1 }
        return Float(requested)
    }
}
