# Critical alerts (#15)

Written 2026-11-29. **Read this before touching anything that decides how loud a
notification is**: `Push/CriticalAlerts.swift`, `PushNotificationContent`, `PushHandler`,
the extension's `criticalAlertGate`, `PushRegistrar.requestCriticalAlertAuthorization`,
the sidebar's Critical Alerts toggle, or the onboarding.

A critical alert plays a sound through the silent switch and every Focus. Apple grants the
entitlement by hand, based on a written request, and can take it back if an app uses it
for anything the request didn't describe. The request was sent on 2026-11-29, and this
note records what it promised. **The rules below are those promises.** Breaking one puts
the entitlement at risk, and with it every user who relies on it.

## The rules

1. **Off by default, per topic, and turned on only by the reader.** A topic is critical
   only after the reader turns on Critical Alerts in that topic's menu and confirms the
   dialog. Nothing turns it on for them: no migration, no default, no "all topics"
   switch, no onboarding step, no server-side or publisher setting. A new subscription
   starts off. `ExtensionPreferences.setCriticalAlerts` takes one topic on purpose.
2. **Only the publisher's most urgent messages.** On an opted-in topic, a message is
   critical when the publisher's `apple.critical` flag is true (ntfy PR 1908), or when
   the message is priority 5 and the publisher didn't set the flag. An explicit
   `critical: false` wins over priority 5. Priority 1–4 is never critical unless the
   publisher explicitly asks.
3. **A muted topic is never critical.** Muting beats opting in.
4. **Only messages Pondping actually read.** The decision runs in the Notification
   Service Extension after it has fetched the message from the reader's own server. The
   relay's generic "New message" (fetch failed, timed out, message gone) is never
   critical, and neither is the push health check or anything Pondping makes up itself.
5. **Never for Pondping's own purposes.** No announcements, tips, reminders, onboarding,
   marketing, "what's new", or the push check. Critical alerts carry the reader's own
   systems' alerts and nothing else.
6. **Permission is asked in context.** `.criticalAlert` is requested only when the reader
   turns the toggle on for a topic, right after the confirmation, and never at launch, in
   the welcome or in Instant Push setup.
7. **The relay stays content-blind.** Priority and the `apple` object never go to the
   relay. The decision is made on the device. Don't add a priority or critical field to
   the relay's API to "help".
8. **Honest copy.** The confirmation says what a critical alert does, which messages use
   it, and that delivery depends on the reader's server and network, so Pondping
   shouldn't be their only alarm. Pondping carries alerts; it isn't a safety device. Don't
   describe it as a medical, life-safety or alarm product anywhere: in the app, in the
   App Store listing, or in docs.
9. **Fail closed.** Every gate's doubt means *not critical*. An unreadable stored
   opt-in reads as no topics. A missing App Group means the extension sees no topics. A
   malformed `apple` object is dropped. A missing build flag means no code path asks for
   anything. Keep it that way: never write a fallback that turns doubt into "critical".
10. **One place decides.** `CriticalAlerts.volume(priority:apple:subscriptionID:isMuted:isFirstAlert:gate:)`
    is the only function that answers "is this critical?".
    `PushNotificationContent` takes its answer and never works it out from the priority
    itself. That was ntfy-ios's bug, which PR 59 fixed.
11. **Once per message, and by the reader's current choices (#106).** A message that is
    already read, or has already alerted on this device, is never critical. The mute state
    and the opt-in are read after the fetch, not before. If the record of what has alerted
    can't be read or written, the message isn't critical (`67-replayed-pushes.md`). Neither is
    one the record may have forgotten (#119, `76-alert-record.md`). Added 2026-12-22 and
    2026-12-23. It only narrows what the request described.

`CriticalAlertsTests` pins rules 1–3, 9 and 10, and `ReplayedPushTests` rule 11. If a change makes one of those tests
fail, the change is wrong unless this note is updated first, and if the change breaks a
promise in the request, ask Eric whether Apple needs to hear about it.

## What the request told Apple

App type "Other": infrastructure and server monitoring alerts, a client for self-hosted
ntfy servers. Frequency: rarely. In summary (Eric edited the final wording):

- Pondping is a client for self-hosted ntfy servers. Its users' own systems publish:
  server monitoring, home automation, backups, uptime checks.
- Critical alerts are only for messages those systems mark as maximum urgency (priority
  5, or explicitly flagged critical), on topics the user opted in individually.
  Examples: a production server or service is down, a smoke or flood sensor in the
  user's Home Assistant setup has triggered, a home security alarm, a UPS on battery.
  Medical and life-safety examples were deliberately left out.
- Off by default; the permission is asked when a topic is turned on; muted topics are
  never critical; the user can turn them off per topic or in system Settings.
- The decision is made on the device, in the Notification Service Extension
  (`ca.pickysysadmin.Pondping.NotificationService`); the relay never sees content or
  priority.
- Never used for marketing, promotions or app announcements.

The request named only `ca.pickysysadmin.Pondping`, since the form takes one bundle ID.

## How it's built

- **`CRITICAL_ALERTS` build flag.** `CriticalAlerts.isEnabledInBuild` is true only with
  that Swift compilation condition. It isn't set in `project.xcproj` yet. Without it,
  the topic menu shows no toggle, `setCriticalAlerts(true, …)` does nothing,
  `.criticalAlert` is never requested, and the extension doesn't even read the system
  setting. The app behaves exactly as it did after #12. The toggle is behind a runtime
  `if` on that constant rather than `#if`, so its code always compiles and can't rot.
- **The opt-in is in the App Group defaults** (`ExtensionPreferences.Key.criticalAlertTopics`,
  comma-separated subscription UUIDs), not a `Subscription` column. A column would mean
  the first `VersionedSchema` V2 and migration stage in a store the extension shares,
  which every earlier issue has avoided. The defaults key also fails closed: missing
  or unreadable means "no topics". `AppEnvironment`'s reload drops ids of topics that
  are gone, after a successful sidebar load only. Test runs keep it in the scratch
  settings suite.
- **`apple` isn't stored.** `NtfyMessage.apple` is decoded leniently (each field on its
  own, `try?` around the object) and read by `PushHandler` straight from the fetched
  message. Nothing else needs it, so there's no schema change for it either.
- **The gate.** The extension builds `CriticalAlerts.Gate` from the build flag, the
  opted-in set and `criticalAlertSetting == .enabled`, after the fetch (#106).
  `PushHandler.criticalAlerts` defaults to `.off`, so a caller that doesn't build one can't make anything critical.
- **Sound.** Always `UNNotificationSound.defaultCriticalSound(withAudioVolume:)`.
  `apple.volume` is used when it's in (0, 1], otherwise 1. A volume of 0 would be a
  critical alert nobody hears. Pondping ships no sound files, so `apple.sound` is
  decoded but ignored, as in ntfy-ios PR 59.
- **The toggle.** In the topic's context menu, after Delete Messages After. Turning it
  on opens a confirmation (`SubscriptionSidebarView.criticalAlertsExplanation`), then
  asks for the permission. If the system says no, an alert says the topic is opted in
  but nothing breaks through until the reader allows it in Settings. Turning it off is
  immediate. It's disabled on a muted topic.
- **Muting keeps the opt-in (#40).** Muting a topic that has critical alerts on leaves
  the opt-in stored, and rule 3 makes it inert: `CriticalAlerts.volume` returns nil for
  a muted topic, and the relay isn't even told about it. Unmuting brings critical
  alerts back as the reader left them. Clearing the opt-in on mute was the alternative.
  It would have made unmuting silently lose a choice the reader confirmed, and the
  disabled-but-on toggle already says "you opted in, but muting wins". Either way the
  muted topic is never critical, so no promise to Apple moves.
- **Upstream status (2026-11-29).** ntfy PR 1908 (the `X-Apple-*` headers and the
  `apple` JSON object) is open and unreleased, and its priority-5 default is still
  being discussed. On today's servers no message has `apple`, so priority 5 alone
  decides, which matches PR 1908's own default. If the merged PR renames the object or
  its fields, update `NtfyAppleOptions` and its tests. Until then a changed shape
  costs only the explicit flag, never the message.

## Switching it on once Apple grants the entitlement

1. In the developer portal, enable Critical Alerts on the `ca.pickysysadmin.Pondping`
   App ID (and on `.NotificationService` too if Apple granted it there).
2. Add `<key>com.apple.developer.usernotifications.critical-alerts</key><true/>` to
   `Pondping.entitlements`, with a comment pointing here. If the portal granted it to
   the extension, add it to `PondpingNotificationService.entitlements` too.
3. Add `CRITICAL_ALERTS` to `SWIFT_ACTIVE_COMPILATION_CONDITIONS` in `project.xcproj`
   for both configurations, at the project level so the app, the extension and the
   tests all get it.
4. Build for a device with `-allowProvisioningUpdates` (ask Eric first), and check the
   signed entitlements with `codesign -d --entitlements -` on the iPhone and Mac builds.
5. Test on a device: opt in a topic, mute the phone, publish priority 5 → it sounds.
   Priority 4 → it doesn't. `X-Apple-Critical: no` at priority 5 → it doesn't (only on
   a server with PR 1908). Not opted in → it doesn't.
   Then the rules #106 added (`67-replayed-pushes.md`), still at priority 5 on the opted-in topic:
   - Replay a push that has already sounded (`POST <relay>/<topic hash>` with its
     `X-Poll-ID`) → silent.
   - Read before its push → silent. Use a server with no `upstream-base-url`, so nothing
     is pushed: publish, let Pondping fetch it, read it on another device with Sync Read
     Status with Server on in both, and wait until it shows as read here. Then `POST` its ID
     to the relay as above. (Taking this device offline instead doesn't work: the push can
     be handled before the read arrives, and then it sounds.)
   - Turn the topic's critical alerts off, then publish → time-sensitive, not critical.

   Then tick #15's first acceptance criterion and close it.

If Apple refuses, leave the flag off, close #15 as won't-fix with Apple's reason, and
keep this note: the code is inert without the flag.
