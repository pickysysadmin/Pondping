# Notification routing, background refresh and onboarding (#13)

Written 2026-11-29. Builds on #8's deep link (`07-last-read.md`) and #12's push
(`11-push.md`).

## Taps and buttons (`NotificationRouter`, `NotificationActions`)

- **The delegate is installed in `willFinishLaunching`**, from `AppDelegate`, on both
  platforms. A tap that launched the app is delivered right after launch, before any
  SwiftUI view has run its task.
- **`AppEnvironment` attaches the handler in its own `init`**, not in a view. The router
  keeps events until then, like `PushTokenBroker`. That's what makes Mark as Read work on
  a background launch, which draws no window and never runs `RootView`'s task.
- **Cold start.** A tap sets `openRequest` before the sidebar has loaded, when
  `RootView.handleOpen` can't act on it (it checks the topic exists). So the launch task
  looks at `openRequest` again after `sidebar.load()`, and if there is one it **replaces
  the session restore**. A token (`handledOpenToken`) stops the `onChange` and the task
  from both acting on it. #8's divider logic is unchanged: `land(on:)` freezes the marker
  before the open moves it.
- **The UI-test deep link now takes the same path.** `UITestFixture.deepLinkArgument` is
  handled inside the seed, through `AppEnvironment.handle(.open)`, before the sidebar
  loads. `LastReadTests.testDeepLinkOpensTheMessageAndKeepsTheDivider` is therefore the
  cold-start acceptance test. The router's parsing of a real response is unit-tested
  (`NotificationActionsTests.routerEvents`). A real tap on a real push has to be checked
  by hand on a device.
- **The delegate methods use the completion-handler form, and call the handler on the
  main actor (#25).** The `nonisolated async` forms crashed every tap that cold-launched
  the app on iOS. The compiler's Objective-C thunk calls the system's handler from the
  cooperative pool, UIKit updates the app snapshot inside it
  (`_updateSnapshotAndStateRestorationWithAction`), and its main-thread assertion aborts
  the app. To the reader, a tap just dismissed the notification. The UI-test deep link
  doesn't go through the delegate, so no test caught it. The repro was a scratch
  XCUITest: launch, go home, `app.terminate()`, `xcrun simctl push booted …` in a loop
  from the shell, then tap the Springboard banner (`NotificationShortLookView`). Don't
  go back to the `async` forms of `UNUserNotificationCenterDelegate`.
- **The pending message waits until the list is on screen (#25).** After the crash fix, a
  cold-launch tap on an iPhone opened the topic but not the message. The launch task set
  `pendingMessageID` while the collapsed split view still showed the sidebar.
  `MessageListView` was built, so its `onChange` pushed `path = [id]`, but its stack
  wasn't on screen and the push was dropped silently, with no pop and no error.
  `restorePendingMessage` now returns early until `onAppear` has set `isOnScreen`, and
  `onAppear` pushes it. The simulator never reproduced this, even with the fixture
  seeded into the App Group store so the system's cold relaunch had data. It launches
  fast enough that the column is up first. Only the device log showed it.
- **A tap while another message is open (#131).** Pushing the detail fires the list's
  `onDisappear`, so #25's wait also held back a tap made while another message of the same
  topic was open: the app came forward on the old message, and Back then opened the tapped
  one. Found on an iPad, and the same on an iPhone. `RootView.handleOpen` now sets `path`
  itself when the topic stays the same and a message is open. The stack is on screen then.
  **Not for another topic**: a new selection empties the stack, and the list comes back and
  opens the pending message itself. A first fix let the list push whenever `path` wasn't
  empty. The outgoing list then pushed before the stack was emptied, and the reader ended on
  the topic. `NotificationTapTests` has a test for each case; before, every test started on
  the list.
- **`NotificationTapTests` taps a real notification** on Springboard, with the app in the
  background and in front. `-PondpingUITestNotify <ntfyID>` makes the seeded app post a
  local notification for that message, built with `PushNotificationContent` like a
  pushed one, 10 seconds out, and lets the router listen in a UI-test launch. A cold
  launch can't be tested this way: the system relaunches the app without the test's
  arguments, so the in-memory fixture is gone. Check that case by hand on a device.
- **`RoutingLog`** (subsystem `ca.pickysysadmin.Pondping`, category `routing`) logs each
  step of a tap, from the router to the pushed detail, at `.notice`, with no content.
  To read it after reproducing on the iPhone, run `sudo /usr/bin/log collect
  --device-udid <udid> --last 15m --output <dir>/dev.logarchive`, then `/usr/bin/log
  show <archive> --predicate 'subsystem BEGINSWITH "ca.pickysysadmin.Pondping"'`. It
  needs root, so Eric runs the collect. In zsh, `log` is a builtin, so use the full
  path.
- **A push that kept the generic "New message"** (the extension's fetch failed) has no
  Pondping ids, only the relay's hash. A tap on it opens the topic the hash names
  (`OpenMessageRequest` with no message) and runs a catch-up.
- **Grouping by topic** was already done in #12 (`threadIdentifier` is the subscription
  ID).
- **Foreground presentation:** banner, list, sound and badge. The reader may be in
  another topic, and the live stream only updates the list. The push check's own push is
  the one that's swallowed.

### Buttons

- **Mark as Read** (background, no `.foreground`) and **up to three ntfy `view` actions**
  (`.foreground`, because a URL can only be opened from the front). `http` actions need
  #7's confirmation in the app, `copy` needs the app anyway, and `broadcast` is Android's.
- **Categories are app-wide, so the extension registers one per distinct set of view
  labels**, named `pondping.message.actions.<sha256 prefix>`, before it hands the
  notification back. ntfy-ios does the same thing. A button carries only its position
  (`pondping.view.<n>`). The response reads the message from the store and takes
  `viewActions(_:)[n]`, so no URL is ever stored in a category.
- At most 50 action categories are kept. When a notification's category has been
  dropped, it keeps its text and loses only its buttons.
- The app registers the base category (Mark as Read only) at launch. Both sides merge
  into what's registered rather than replace it.
- Mark as Read tells the server at the next catch-up, not at once (#123, `79-outbox-gate.md`).
- Mark as Read calls `setRead` and does **not** move the last-read marker. That's #8's
  rule: read state and the marker are separate.

### Dismissing, and reading in the app (#26)

- **Dismissing a notification doesn't mark its message read.** It's a decision, not a
  gap. A swipe can mean "not now" as easily as "seen it", and Pondping treats unread as a
  backlog. Mail and Messages don't count a dismissal as reading either. Also,
  `.customDismissAction` reports single swipes but not a notification rolling off the
  lock screen or being dropped by the system, so the count would follow the reader only
  some of the time. If someone asks for it, the fallback is an opt-in setting, off by
  default: `.customDismissAction` on the categories, plus a `.markRead` mapping for
  `UNNotificationDismissActionIdentifier` in `NotificationRouter.event`.
- **Reading in the app clears the notification.** `DeliveredNotifications.removeRead`
  runs inside `AppEnvironment.updateBadge`, so it runs on every read-state change, on
  every extension write and when the app comes back to the front. It reconciles: any
  delivered notification whose message isn't stored and unread is removed. That covers
  opening a message, Mark as Read, mark all read, a deleted topic and a retention prune.
  One store call (`readStates(of:)`) answers for the whole delivered set.
- Request identifiers come from APNs, so notifications are matched on `userInfo`, not by
  identifier. There are two kinds, with different rules:
  - **Rewritten** (the extension's `pondping_*` ids, `NotificationRouter.messageID(in:)`):
    removed when the message is read **or missing**. The extension stores the message
    before it shows the notification, so missing means deleted, pruned or replaced.
  - **Relay-only** (the extension didn't finish, so the relay's generic push is shown):
    the payload's `hash` goes through `RelayTargets` to a subscription, and `poll_id`
    is the ntfy message id. Removed only when the message is stored **and read**,
    because the app may not have fetched it yet.
  - Neither, such as the push check's notice or a removed topic's push: left alone.
- **The relay-only case is the usual one on the Mac.** The first version handled only
  rewritten notifications and didn't work there. The log showed the system killing the
  extension for "sluggish startup" on 43 of 50 pushes in a week, before it ran any of
  our code (#27).
- A push for a message the app had already streamed and the reader had already read
  still shows briefly. The next reconcile removes it, because `upsert` keeps read state.
- No tests cover it end to end: push is off in unit and UI test hosts, so nothing calls
  `updateBadge` there. `DeliveredNotificationsTests` covers the rule and the store
  lookup. Checked by hand on an iPhone (2026-12-01): reading in the app cleared the
  lock-screen notification. Checked on the Mac the same day, with the relay-only
  fallback: reading in the app cleared it from Notification Centre.
- **To debug it on the Mac:** in `/usr/bin/log show --predicate 'process == "Pondping"'`
  (zsh's own `log` builtin shadows the tool), each check shows as `Getting delivered
  notifications` / `Got N delivered notifications`, and a removal as a following
  remove call. usernoted's `serviceExt` lines show whether the extension ran at all.

## Background refresh (`BackgroundRefresh`)

- `BGAppRefreshTask` `ca.pickysysadmin.Pondping.refresh` (the `fetch` mode plus the
  identifier are in `Pondping-Info.plist`), handled on the scene in `PondpingApp`, and
  scheduled as the app leaves the front and at the start of each run (#89,
  `53-background-time.md`). The earliest start is
  30 minutes out; iOS decides the actual timing.
- A run does, in this order: every subscription's `?since=` catch-up, relay topics
  included, as a safety net; the queued clears (#28) and deletes (#42);
  `pruner.pruneIfDue()`; `push.keepFresh`; and last the attachment downloads, awaited
  (#33, `20-background-attachments.md`). `AppWiringTests` pins the list (#108).
- **macOS:** `NSBackgroundActivityScheduler` every 30 minutes, which skips the poll
  while the live streams are up.
- **The relay's 60-day expiry.** `PushRegistrar.keepFresh` re-registers only when the
  last accepted registration is **more than 7 days old**, or, since #125, when the relay
  may hold something other than what's wanted (`81-relay-records.md`). Sending on every
  refresh would spend the shared relay's request budget
  (#20) for nothing. A background launch has no token, so it calls
  `registerForRemoteNotifications`. The token's arrival sends the registration, and
  `keepFresh` waits up to 10 s for it. The refresh itself moves on after 10 s (#102).

## Onboarding

- **Welcome** (`WelcomeView`), shown on a first launch with no servers, and only once,
  whichever button closes it (`onboarding.welcomeSeen`). It explains the privacy model in
  four plain points. Swiping it away is disabled.
- **The notification prompt moved.** It used to come at launch. Now, if the welcome is
  going to show, the launch only registers with APNs (which needs no permission), and
  `finishWelcome()` asks for permission. That way the prompt comes after the reader knows
  what notifications are for. Every later launch asks as before (the system shows the
  prompt only once).
- **A server added without the welcome finishes it (#110).** A topic link replaces the
  welcome (`15-links.md`), and once its sheet had added a server the welcome never showed
  again, so nothing ever asked for permission. Two places now treat having a server as
  having finished the welcome:
  - `RootView` calls `finishWelcome()` once no sheet is up and there's a server. That's
    after the Subscribe step, so the prompt doesn't cover it, and it comes even if the
    reader cancels that step.
  - `prepareStore()` marks it seen at launch, before `startPush()` decides whether to ask.
    This repairs installs already in that state, and covers a Mac login launch, which has
    no window. If the store can't be read, nothing is marked.
  - The welcome itself isn't shown afterwards. Its button is Add Your Server, which the
    reader has done.
- **Instant Push** (`PushSetupView`): how it works, the `server.yml` lines with the
  server's own stored address as `base-url` and the relay URL from Settings, a Copy
  button, and the check. **Add Server pushes it after adding a self-hosted server**
  (ntfy.sh closes as before), and each relay server's row in Settings opens it from a
  bolt button.
- Test runs skip the welcome unless `-PondpingUITestShowWelcome` is passed, so the other
  UI tests start on the app itself.

## The push health check (`PushHealthCheck`)

**Decision (Eric, 2026-11-29): a random throwaway topic.** The check publishes to
`pondping-check-<20 random [a-z0-9]>` on the reader's server, with the server's saved
sign-in. It registers that topic's hash with the relay for this device, next to the
subscriptions' (`PushRegistrar.addTemporaryHash`, first in the list so the 200-hash cut
can't drop it), waits up to 25 s for the push, then takes the hash back out. Nothing
lands in the reader's feeds, and nothing new leaves the device: the server gets one
message from its own user, and the relay gets one more random topic hash.

- **What a "working" result proves:** ntfy forwarded the poll request, `base-url`
  matches the stored address (the hashes agree), the relay pushed, and APNs delivered.
- **Arrival:** in front, `NotificationRouter.willPresent` asks the check about every
  push's hash and swallows the check's own. If the phone is locked mid-check, the
  extension can't hand the push to the app. So the app writes the pending hash to the
  App Group (`ExtensionPreferences.pushCheck.pending`), and the extension recognises it
  (`PushHandler.Outcome.pushCheck`), records the arrival, shows "Instant push works"
  passively (`PushCheckNotice`), and posts the store-change signal. The app reads the
  arrival back.
- **Outcomes:** `working` and `notConfigured` are verdicts, and only those are kept, per
  server (`push.checkResults`), for Settings' row: "Instant push working / not configured /
  not checked". The rest say nothing about the server's wiring and are shown only on the
  screen: `publishRefused` (a 403, with the ACL to add:
  `ntfy access <user> 'pondping-check-*' write-only`), `publishFailed`, `relayFailed`,
  `notificationsOff`, `noToken`, and `unsupported` (ntfy.sh).
- The test message isn't deleted. ntfy has no delete for it, and it expires with the
  server's `cache-duration` on a topic nobody reads.
- **UI tests** pass `-PondpingUITestPushCheck working|notConfigured` for a stubbed check
  with no network. The real logic is covered in `PushHealthCheckTests`.
- **Not verified end to end in this session.** Checking a configured server needs a
  server with `upstream-base-url` pointed at the relay, and a build that registers with
  APNs. Test runs never register (`isPushEnabled`), so this is a check by hand (see
  below).

## By hand, on a device

1. Fresh install: the welcome shows, then the notification prompt after it closes. On
   another fresh install, open an `ntfy://` link first and add its server: the prompt comes
   when the sheet closes (#110).
2. Add a self-hosted server that points at the relay. Instant Push opens, and Check reports
   **Working**. Do the same with a server that doesn't point at the relay: **Not
   configured**. Settings' row shows each result.
3. Lock the phone during a check: "Instant push works" shows, and the app reports
   Working when it's reopened.
4. Quit the app, publish, and tap the notification: the topic opens on that message with
   the divider. Do it again with Mark as Read: the badge drops and the app doesn't open.
   Do it again with a message that has a `view` action: its button opens the URL.

## For later issues

- **#16 (macOS polish):** check the router by hand on the Mac (click and buttons on a
  notification while quit), and that the refresh scheduler fires (`log stream`, as for
  #11's pruner). Mac notification buttons show under "Options".
- **#17 (accessibility):** the welcome's points are combined elements. Check the order
  and the headline trait with VoiceOver. The push check's result is one combined
  element too.
