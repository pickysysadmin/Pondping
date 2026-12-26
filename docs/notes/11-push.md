# Push: APNs, the relay and the Notification Service Extension (#12)

Written 2026-11-28. The relay side is eric/Pondping-Relay (its `docs/API.md` is the
contract). How a server admin sets up their server is in [`server-setup.md`](server-setup.md).

## The flow

```
publisher → ntfy ──POST /<hash>, X-Poll-ID──▶ relay ──APNs {hash, poll_id}──▶ device
NSE ──GET <server>/<topic>/json?poll=1&id=<poll_id>──▶ ntfy
NSE: store the message, rewrite the notification, set the badge
```

## Targets

- **One extension for every platform.** `PondpingNotificationService` is an
  `app-extension` target with the same `SUPPORTED_PLATFORMS` as the app
  (`iphoneos iphonesimulator macosx`), embedded in `PlugIns/` by the app's "Embed
  Foundation Extensions" copy phase. macOS supports Notification Service Extensions too,
  and the relay takes `platform: macos`.
- **Shared code is compiled in, not linked.** The extension's own folder,
  `PondpingNotificationService/`, holds only `NotificationService.swift` and its privacy
  manifest. It compiles 36 of the app's files plus `EmojiAliases.json`, listed as
  `membership-exceptions` → `inclusions` on the `Pondping` folder in `project.xcproj`. A
  framework would be cleaner, but it adds a target, an embed step and `public` everywhere,
  and the extension needs only networking, persistence, attachments and `Push/`.
  **A shared file must stay free of SwiftUI and the app's main-actor types**: it compiles
  in a target that has neither. That's why `ExtensionPreferences` repeats two
  `AppSettings.Key` strings rather than referencing them (a test pins them together).
- **How to add a file to the extension:** add it to the `inclusions` list for
  `PondpingNotificationService` in `project.xcproj`. The list was made by converting the
  project to pbxproj (`xcodebuild -convert-project pbxproj`), adding a
  `PBXFileSystemSynchronizedBuildFileExceptionSet`, and converting back
  (`-convert-project xcproj`). That round trip is the reliable way to learn the JSON
  format's shape for something new.
- `PondpingNotificationService.entitlements` has the same App Group and Keychain group as
  the app. `PondpingNotificationService-Info.plist` carries only `NSExtension`; the rest
  is generated. The Mac builds from `PondpingNotificationService-Info-macOS.plist`, which
  adds `Subsystems`. Without it, usernoted kills the extension before it runs
  (#27, `18-mac-extension-startup.md`). Both sit at the repo root, like the app's, because anything inside a
  synchronized folder is copied into the bundle.
- The extension has its own `PrivacyInfo.xcprivacy` (UserDefaults, reason `1C8F.1`, for
  the App Group suite). The app's manifest gained `1C8F.1` next to `CA92.1`. Since #18 both
  also declare file timestamps and disk space (`90-app-store-submission.md`).

## Entitlements and signing

- The app has `aps-environment = development` and
  `com.apple.developer.usernotifications.time-sensitive`. Archiving re-signs the APNs
  environment as `production`.
- **Native macOS uses a different APNs key.** iOS and iPadOS read `aps-environment`, but a
  native Mac app reads `com.apple.developer.aps-environment`. With only the iOS key, the
  Mac build signed without complaint and the signed app simply had no APNs entitlement
  (found with `codesign -d --entitlements -`). Both keys are in `Pondping.entitlements`,
  and signing keeps only the one each platform's profile has: the iPhone app carries
  `aps-environment`, and the Mac app carries `com.apple.developer.aps-environment`.
  Check both with `codesign` after any entitlements change. The extension needs neither:
  APNs registration is the app's.
- `RelayRegistration.Environment.current` comes from the `aps-environment` in the
  embedded provisioning profile (#24), so a Release build run from Xcode, which has
  sandbox tokens, registers as `sandbox`. TestFlight and App Store builds have no profile
  and register as `production`. With no readable profile, it's `sandbox` under `DEBUG`
  and `production` otherwise. A mismatch makes APNs answer `BadDeviceToken`, and the
  relay deletes the token.
- The new bundle ID `ca.pickysysadmin.Pondping.NotificationService` and the two
  capabilities need provisioning: a device or Mac build has to run once from Xcode, or with
  `-allowProvisioningUpdates`. The iOS simulator needs none.

## Registration (`PushRegistrar`, `RelayClient`, `RelayTargets`)

- **Recompute after every store change, send only on a difference.** The relay keeps
  exactly the last set sent per token, so instead of hooking subscribe, unsubscribe,
  remove-server and mute separately, `AppEnvironment`'s `reload` asks the registrar to
  recompute, without waiting for it (#102). It sends when the set, the token or the relay URL differs from what the
  relay last accepted. A new token, the launch and a relay URL change always send, which
  also resets the relay's 60-day expiry.
- **Unregistering is an empty set.** Unsubscribing from the last relay topic sends
  `hashes: []`, which the relay treats as `DELETE`. Changing the relay URL sends
  `PUT` to the new relay, then `DELETE` to the old one (the other way round until #102,
  `63-slow-relay.md`). Since #85 the `DELETE` is
  queued and saved until the old relay answers 2xx, a `PUT` waiting to retry stops when
  the URL moves, and a `PUT` the old relay accepts after the move is followed by a
  `DELETE` (`51-relay-moves.md`). Since #125 what each relay may hold is one saved record
  (`81-relay-records.md`).
- **Retries.** `429` and `5xx` are retried after 5 s, 30 s and 120 s, or after
  `Retry-After` when it's longer (capped at 300 s). Any other `4xx` isn't retried and
  shows in Settings, since the relay says it's a bug.
- **`503 over_capacity` isn't retried (#37).** The relay's daily registration budget
  (Relay#10 writes, Relay#16 reads) is spent, and since Relay#16 even an unchanged
  `PUT` or a `DELETE` for an unknown token can get it. `Retry-After` is the seconds
  until 00:00 UTC, so quick retries would only spend requests. `RelayClient` branches
  on the body's `error`, not the status: `over_capacity` becomes `.overCapacity`, while
  `503 unavailable` (Relay#12) and a `503` with no JSON (a proxy) stay `.unavailable`
  and keep the retries.
  - **Waiting it out.** The registrar keeps `now + Retry-After` (capped at a day; 00:00
    UTC without one) and sends nothing to that relay before then: a store
    change or push check would only get another `503`. Moving to another relay still
    sends. Once the time has passed, `retryIfDue()` sends again when the app comes to
    the front (`AppEnvironment.didBecomeActive`) or background refresh runs
    (`keepFresh`, which goes ahead even if the registration is fresh). No timer is kept
    for a reset hours away. Since #125 the wait is saved, for background launches. A launch
    that gets a token sends anyway (`81-relay-records.md`).
  - **What's shown.** `.atCapacity(stillRegistered:retryAt:)`, not a failure, with the
    reset in the reader's own time: "The relay is at capacity today. Notifications keep
    working, and Pondping will try again after 4:00 PM." ("tomorrow after …" when it
    falls on their next day). `stillRegistered` is true when the last registration
    this relay accepted is inside its 60-day expiry and covers every hash that would be
    sent (saved per relay since #125). Otherwise:
    "…, so new topics won't get notifications yet." The push check shows the same text.
  - **No "relaunch to retry" instruction.** Readers usually have nothing to do, because
    the existing registration keeps working, and on iPhone switching away and back
    doesn't relaunch. So the app retries by itself instead.
- **What's sent:** the token, `platform`, `env` and the hashes. Nothing else. No server
  address, topic or credential leaves the device toward the relay.
- **Which topics.** Servers with `usesRelay` (everything but ntfy.sh, set when added in
  #6). Sidebar order, cut at the relay's 200-hash limit. **Muted topics aren't
  registered**: without Apple's notification-filtering entitlement the extension can't
  drop a push, so the only way to keep a muted topic quiet is for the relay never to send
  it. `RelayTargets.target(for:)` still matches a muted topic, so a push already on its
  way is delivered passive and silent rather than as the generic text.
- **No per-server opt-out yet.** #6 asked whether a self-hosted server can opt out.
  `usesRelay` exists, but nothing in the UI changes it: there's no server detail screen.
  Left for when there is one.
- **Permission** is asked for when the welcome ends, on a first launch (#13,
  `12-routing-onboarding.md`), and at launch after that, where the system no longer
  prompts. Neither holds up the first sync.
  `registerForRemoteNotifications` is called whatever the answer, so allowing
  notifications later in Settings works without a relaunch.
- The token reaches `AppEnvironment` through `PushTokenBroker`, because SwiftUI builds the
  app delegate apart from the environment and either can be ready first.
- **Test runs** (UI tests and the unit-test host) don't prompt, don't register with APNs
  or the relay, and don't set the badge (`AppEnvironment.isPushEnabled`).

## The extension (`NotificationService`, `PushHandler`, `PushAttachmentLoader`)

- `PushHandler` does the work, apart from the extension, so unit tests drive it with an
  in-memory store and a stub fetch. In order: parse `{hash, poll_id}` (`PushPayload`
  checks both against the relay's rules), match the hash, read credentials, fetch
  `?poll=1&id=`, `upsert(… advancesSyncMarker: false)` (#4), read the row back, and build
  `PushNotificationContent`. Any failure returns `.generic(reason)`, and the relay's
  "New message" is delivered unchanged, or silently for a muted topic or a repeat (#106,
  `67-replayed-pushes.md`). The reason is logged with `os.Logger`, and it
  holds nothing about the message.
- **Timeouts:** an ephemeral session, 15 s per request and 20 s overall, inside the
  system's roughly 30 s. `serviceExtensionTimeWillExpire` cancels the work and hands back
  the best content so far.
- **Concurrency:** `Delivery` holds the content handler and the best content behind a
  lock. Each update edits a fresh `mutableCopy` and swaps it in, so a timeout never hands
  back a half-edited notification. The handler is called once.
- **Content:** with a message title, it's `title` with the topic in `subtitle`; without
  one, the topic is the title (ntfy's apps do the same). Emoji tags go in front of the
  title (`EmojiTags`, #7). A markdown body is reduced with `MarkdownDocument.plainText`; a
  plain body is left alone. `threadIdentifier` is the subscription's UUID. `userInfo`
  gains `pondping_subscription_id` and `pondping_message_id` for #13's tap handling.
- **Priority → interruption level:** 1–2 passive and silent, 3 active with sound, 4–5
  time-sensitive with sound. Only a message's first alert, while it's unread (#106).
  `relevanceScore` is priority / 5. Critical alerts are #15 (`13-critical-alerts.md`).
- **Badge** = unread messages outside muted topics (`UnreadCounts.badgeCount`). The
  extension sets it on each rewrite, and the app sets the same number after every store
  change (ntfy-ios PR 24). This answers #4's question about muted topics and the badge.
- **Attachments:** `PushAttachmentLoader` downloads an attachment of any type (#33; until
  then images only) on the subscription's own server, under the reader's policy and cap,
  which it reads from the App Group mirror (`ExtensionPreferences`). The cap is also
  lowered to 5 MB. The file goes through `AttachmentFiles.install` and
  `setAttachmentLocalPath`, as in the app. For an image, a *copy* goes to
  `UNNotificationAttachment`, which moves what it's given. Bigger files are left for the
  app's sweep, which background refresh now runs too. See `20-background-attachments.md`.
- **Telling the app:** after a write the extension posts the Darwin notification
  `ca.pickysysadmin.Pondping.storeDidChange` (`StoreChangeSignal`). The running app
  reloads both panes, the badge and the download queue. Darwin notifications aren't
  queued for a suspended app, so the app also reloads when it becomes active.
- **Memory (#24):** 4–6 MB without a debugger, flat with the store's size. Each push
  saves a per-step report to the App Group (`MemoryProbe`), and Settings → About shows
  its peak. Keep the extension to lookups by key and counts. See `17-extension-memory.md`.
- **The orphan sweep and the extension:** the app's launch-time orphan sweep (#10) could
  delete a file the extension had installed but not yet recorded. The window ran until
  the folder walk ended, and the row kept its path, so it was never fetched again. Since
  #82 the sweep leaves files installed in the five minutes before it started, and queues
  again any row whose file is missing. See `48-attachment-queue.md`.

## Settings

The Notifications section (the placeholder from #9) now shows the push status
("On for N topics", "Notifications are off", or the relay's error), a link to the system
notification settings on iOS when they're denied, and the relay URL. The relay URL is a
text field that saves on Return after `RelayClient.normalizedURL` accepts it, plus a
"Use the Pondping Relay" button when it isn't the default. It's stored only when it
differs from the default (`AppSettings.Key.relayURL`).

## App Group preferences mirror

`AppSettings` still owns every setting in `.standard`. The extension can't read that, so
`AppSettings` writes the attachment policy and size cap into the App Group suite
(`ExtensionPreferences`) at launch and on every change, under the same keys. Test runs
pass no mirror, so they never write the shared suite.

## What #13 and later inherit

#13 built the first two below: see `12-routing-onboarding.md`.

- **Foreground presentation and taps (#13).** There's no `UNUserNotificationCenterDelegate`
  yet, so a push that arrives while the app is in front is stored but not shown as a
  banner, and a tap only opens the app. Read `PushNotificationContent.UserInfoKey`'s
  two ids and call `AppEnvironment.open(subscription:messageID:)`.
- **Background refresh (#13)** can call `PushRegistrar.sync(force: true)` to keep the
  60-day expiry fresh on devices that seldom launch.
- **Mute UI (#40).** Built as Mute / Unmute in the topic's context menu and the Mac's
  Topic menu, through `AppEnvironment.setMuted` and `SubscriptionManager.setMuted`. As
  predicted, it needed no push wiring: the manager's store change runs the reload, which
  re-registers without the muted topic's hash and updates the badge and the menu bar
  extra. `PushRegistrarTests` pins the mute and unmute round trip.
- **Critical alerts (#15)** were built as `CriticalAlerts`, which passes `criticalVolume`
  into `PushNotificationContent` rather than extending `level(priority:isMuted:)`. See
  `13-critical-alerts.md`.
