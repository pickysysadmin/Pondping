# Settled decisions that no test protects (#108)

Written 2026-12-22, against `688a77e`. It lists the decisions in `docs/notes/` and in #20 that a later
change could undo, and says which have a test that would fail. Eric picked all 19 gaps marked **Yes**
below, and they now have tests, as does 6, which cost one line. #113 closed 4, 5 and 13 the same day.
The other 16 gaps are still open.

**The finding:** the logic was well covered. The gaps were of two kinds:

- **Wiring**: the closures and step lists in `AppEnvironment`, the order of work in `RootView`, the
  notification delegate, the extension's own file, and the plists. The unit tests mostly build their own
  copy of each piece, so they pass whatever the app does with it.
- **Values**: many limits are tested only against themselves (`count == Limits.maxTags`). That proves the
  limit is applied, but any new value passes.

## The tests that were added

| Where | Gaps | What it covers |
|---|---|---|
| `PondpingTests/AppWiringTests` | 1, 3, 4, 8, 9, 10 | The app's own `AppEnvironment`, over an in-memory store and a scripted server |
| `PondpingTests/SettledValuesTests` | 2, 6, 20, 21, 37, 38 | The values, written out as numbers |
| `PondpingTests/SubscriptionManagerTests` | 5 | A Keychain save that fails adds no server |
| `PondpingUITests/MessageFlowTests`, `DeleteTests` | 16, 17 | An `http` action's tap sends nothing; a swipe all the way across deletes nothing |
| `scripts/check-decisions.sh`, run before every unit run | 4, 7, 8, 11, 12, 13, 18, 19, 29, 30 | Entitlements, plists, which code may call what, and the order of the extension's steps |

- **Each was seen to fail with its decision undone**, then the code was put back. The script was tried
  against 25 undone decisions in a scratch copy.
- **Code that moved, with no change in what the app does:** the steps for coming to the front went from
  `RootView` to `AppEnvironment.returnToFront()`. Background refresh's steps have names. The rule for
  which critical-alert opt-ins to keep is `AppEnvironment.criticalAlertTopicsToKeep`.
  `AppEnvironment.init` takes an optional `makeAPI`, for the scripted server. #113 moved the steps for
  going to the background to `AppEnvironment.leaveFront()`.
- **`updateBadge` does nothing in the unit-test host.** The tests share a bundle ID with the Pondping
  installed on the same Mac, so testing Mark as Read would have changed its badge and cleared its
  notifications.
- **The fixture's `fx0m2` has a second action, an `http` one**, for the test of 16.
- **Changing a value on purpose** means changing `SettledValuesTests` too. That's the point: the number
  has to be changed twice, once by someone who has read why.
- **The script reads text, not Swift.** It catches the direct way to undo each decision, not every way
  round it. When code it looks for moves, it fails and says so.

## How it was checked

- Every note from 00 to 69, `server-setup.md` and #20's Decisions were read.
- Every unit and UI test file, and the test support files, were read in full, setup included.
- "Pinned" means an assertion that would fail was found, not just a matching name or issue number.
  Only the tests added here were proved by undoing the decision. For the rest, "pinned" is a judgement
  from reading.
- Audit fixes have a test for each finding ID, so notes 26 to 69 mostly get one row each.
- UI tests marked **Mac UI** run only with Eric at the machine, so they catch less than their count
  suggests.

### Tests that can pass without checking anything

- **`NtfyCredentialStoreTests`** accepts "missing entitlement" from the Keychain and returns, on purpose.
  So it stays green if the Keychain group is removed from the entitlements, the mistake it looks like it
  would catch. `check-decisions.sh` catches that now (12).
- **`PerformanceTests` (unit)** looks its budgets up by name, and some names contain the page size. A
  measurement with no baseline is printed and never fails, so changing the page size from 500 switches
  those budgets off. `SettledValuesTests` now fails first.
- **`LiveServerTests`** skips unless `.env` is loaded, so nothing should count on it.

## Ranked gaps

Grouped by what a silent regression would cost the reader. **U** is unpinned, **P** partly pinned. 37 to 39
were found last and are numbered out of order, so the other numbers didn't move.
"Source check" means `check-decisions.sh`; the two older scripts weren't changed. The rows are as they were
found, line numbers included. **Yes** marks the ones that now have a test.

### Lost messages or data

| # | Decision | Where | If it's undone | Suggested test |
|---|---|---|---|---|
| 1 (P) | Coming back to the front, streams open before queued server deletes go out, and the sender holds a server's deletes until its catch-up (#99, note 60) | `RootView.swift:179`, `AppEnvironment.swift:438` | A queued delete removes an update the reader never saw, from the server too. The rule is pinned in `SequenceOrderTests`, but with the test's own `isHeld` | **Yes.** Unit, after moving the `.active` steps into an `AppEnvironment` method |
| 2 (U) | The background task identifiers and modes in `Pondping-Info.plist` match the code (#11, #13) | `Pondping-Info.plist:46`, `BackgroundRefresh.swift:28`, `RetentionPruner.swift:36` | Background refresh stops. ntfy.sh topics, which get no push, lose whatever ages out of the server's cache | **Yes.** Unit, iOS, reading `Bundle.main` as `QuickActionTests` does |
| 3 (P) | Background refresh's steps: catch-up first, attachments awaited and last (#33, #89, #103) | `AppEnvironment.swift:454` | Attachments expire on the server before they're kept. The step runner is pinned, the app's list isn't | **Yes.** Unit, if the steps get names a test can read |
| 4 (P) | Leaving the app commits a pending delete, and `.inactive` doesn't stop the streams (#42, #6) | `RootView.swift:196` | A deleted message's files wait for a relaunch, or each glance at Control Centre polls the server | **Yes** (#113). Unit for the steps, source check for `.inactive` |
| 5 (P) | A failing Keychain save stops Add Server before the server row is written (#6) | `SubscriptionManager.swift:184` | A server that can't sign in, with no error | **Yes** (#113). Unit, with a store that throws |
| 6 (P) | The live stream's 90 s idle timeout, twice ntfy's keepalive (#3) | `NtfyClient.swift:112` | Under 45 s, every quiet stream drops and reconnects for good | **Yes.** Unit, one line, added with 38 |

### Wrong or missing notifications

| # | Decision | Where | If it's undone | Suggested test |
|---|---|---|---|---|
| 7 (U) | The Mac extension's `Subsystems` key, in a plist of its own (#27) | `PondpingNotificationService-Info-macOS.plist` | Every push on the Mac shows "New message". This happened once | **Yes.** Source check: the key is there, the project uses the file, and the two plists otherwise match |
| 8 (U) | A tap that launches the app is kept until the handler attaches, and the delegate is installed in `willFinishLaunching` (#13) | `NotificationRouter.swift`, `AppDelegate`, `AppEnvironment.init` | Tapping a notification opens the app on the wrong screen | **Yes.** Unit for the queue, source check for where it's installed |
| 9 (U) | A tap on a generic "New message" opens the topic and then catches up. Mark as Read on a notification saves, reloads and sends the clear (#13, #28) | `AppEnvironment.swift:655` | The tap or button does nothing | **Yes.** Unit, with an in-memory environment |
| 10 (U) | Critical alerts: opt-ins are dropped for a removed topic, only after a good sidebar load, and muting keeps them (#15, #40) | `AppEnvironment.swift:347` | An opt-in is lost, so an urgent alert stays quiet, or one outlives its topic | **Yes.** Unit. It's a promise in note 13 |
| 11 (U) | Critical alerts: the system permission is asked for only from the reader's toggle, after a confirmation (#15) | `AppEnvironment.swift:888`, `SubscriptionSidebarView.swift:96` | A promise made to Apple breaks | **Yes.** Source check: one caller of each function |
| 12 (U) | App and extension entitlements: both APNs keys, time-sensitive, the same App Group and Keychain group (#12) | the two `.entitlements` files | No push on one platform, or the extension can't sign in | **Yes.** Source check. The Keychain tests don't cover it: without the entitlement they pass |
| 13 (U) | The extension signals the app after storing, registers the category before handing content back, and reads the critical gate after the wait (#12, #13, #106) | `NotificationService.swift:112` | A stale list, missing buttons, or a turned-off critical alert that still sounds | **Yes** (#113). Source check. `PushHandler`'s own logic is pinned |
| 14 (U) | Registering with APNs doesn't depend on the notification permission (#12) | `PushRegistrar.swift:172`, `AppEnvironment.swift:591` | Allowing notifications later needs a relaunch | Unit, only if the notification centre is put behind a protocol. Low value for the work |
| 15 (P) | Notification delegate: the completion-handler form on the main actor (#25), `.list`, `.sound` and `.badge` in front, and the push check's own banner hidden (#13) | `NotificationRouter.swift` | A crash on a cold-launch tap, or a stray test notification | Source check for the form. The cold launch itself can't be tested |
| 37 (P) | Re-registering after 7 days, well inside the relay's 60, and never sending more than the relay's 200 topics (#12, #13) | `PushRegistrar.swift:158`, `RelayTargets.swift:32` | Past 60 days the relay forgets a quiet device, or refuses the whole registration: no pushes. Both are tested only against their own constants | **Yes.** Unit, one line each |

### Behaviour

| # | Decision | Where | If it's undone | Suggested test |
|---|---|---|---|---|
| 16 (P) | An `http` action sends nothing until its confirmation is accepted (I19, I20) | `MessageDetailView.swift:340` | One tap sends the publisher's request. The dialog's words are pinned; the order rests on a `tap-rule` comment | **Yes.** UI test, since no unit test reaches the dialog |
| 17 (P) | No full swipe to delete (#42) | `MessageListView.swift:533` | A long swipe deletes, with only the undo to save it | **Yes.** One step added to `DeleteTests` (UI) |
| 18 (U) | Delete, Unsubscribe and Mark All as Read (Topic menu) have no shortcut, and no menu item uses a bare key (#16, #42, #62) | `AppCommands.swift` | ⌫ in a text field deletes a message | **Yes.** Source check |
| 19 (U) | Settings are read through `SettingsStoring` only, never `@AppStorage` (#107) | app-wide | A launch argument can set the relay again. `SettingsStoreTests` covers the store, not code that goes round it | **Yes.** Source check |
| 20 (U) | The menu bar extra is off by default (#21). Open at Login is the system's own setting, so it has no default here | `AppSettings.swift:353` | The app adds itself to the menu bar unasked | **Yes.** Unit, one line |
| 21 (P) | The 10 s undo window and the 30 s to 10 min retry delays (#42, #28) | `MessageDeleter.swift:46`, `OutboxSender.swift:97` | Too little time to undo, or a server asked too often. Tests pass their own values | **Yes.** Unit, one line each |
| 22 (P) | With Mark Read When Opened off, opening still moves the last-read marker (#8, #9) | `MessageDetailView.swift:302` | The divider stops following the reader | UI test, or unit if the step moves to a model |
| 23 (P) | The detail closes when sync removes the open message (#6) | `MessageDetailView.swift:285` | A blank page. Only the reader's own delete is tested | UI test |
| 24 (P) | Cancel stops a server test, and the fields are locked during one (#96) | `AddServerView` | The sign-in can change mid-test. The manager's side is pinned | UI test. Low value |
| 25 (U) | At launch, pruning runs before the attachment sweep, once (#11) | `AppEnvironment.swift:548` | Files are downloaded and then deleted | Unit, with 1 |
| 26 (U) | The Mac starts its services with no window (#21) | `AppDelegate` | Open at Login syncs nothing until a window opens | Source check |
| 27 (U) | Stepping out of the app doesn't end a visit, and Back scrolls the closed message into view (#8) | `RootView`, `MessageListView` | The reader loses their place | UI test. Low value |
| 28 (U) | A delete is registered with the system's undo on the Mac only (`menuUndoManager`, #42) | `MessageDeleter.swift:88` | On the Mac, ⌘Z does nothing. On iOS, a shake could ask twice | Unit, one line |
| 38 (P) | The values of the size and time limits (#48, #71, #81, #105; list below) | several files | A raised limit brings back the memory or disk problem it fixed; a lowered one cuts real messages. No test fails either way | **Yes.** Unit, one test with a line for each value |

### Privacy, packaging and appearance

| # | Decision | Where | If it's undone | Suggested test |
|---|---|---|---|---|
| 29 (U) | No iCloud: `cloudKitDatabase: .none` and no iCloud entitlement (#20) | `Models.swift:433`, the `.entitlements` files | Messages could leave the device. It takes both changes, so it's unlikely by accident, but it's principle 1 | **Yes.** Source check |
| 30 (U) | A message's `icon` URL is never fetched (#5) | nothing uses it | A publisher learns when a message is read. The network script would flag a new `URLSession` read, but not an `AsyncImage` | **Yes.** Source check: no `AsyncImage` |
| 31 (U) | The `.storekit` file isn't in the app (#65) | it's in `PondpingTests/`, not `Pondping/` | Test data ships | Unit, one line |
| 32 (P) | The build-date script runs on every build (#61) | `project.xcproj:102` | About shows an old date | Source check |
| 33 (U) | The privacy policy's address (#78) | `AppContact.swift:21` | A dead link App Review follows | Unit, one line |
| 34 (P) | The iPhone's 60% rule for a seen row (#8) | `MessageListView.swift:952` | The marker moves too early. The Mac's copy is pinned | Not worth it alone; sharing the Mac's constant fixes it |
| 35 (U) | `columnVisibility = .all`, the theme repeated on sheets, a badge only for non-default priority, disabled rather than hidden menu items, the critical-alert wording | several views | It looks wrong, and it's visible | No. Screenshots before a release catch these |
| 36 (U) | The store's autosave is off (#4) | `SwiftDataStore.swift:42` | Probably nothing: a context made by hand doesn't autosave anyway | No |
| 39 (U) | Saving a new relay in Settings tells the registrar, which removes the device from the old one (#85) | `SettingsView.swift:469`, `AppEnvironment.swift:814` | The old relay keeps the device's token and topic hashes. The registrar's side is pinned, the call isn't | Source check. Low value |

**The values item 38 covers**, none of them stated in a test before `SettledValuesTests`:

| Limit | Value |
|---|---|
| `NtfyClient`: poll body, single message, lines in a single answer, buffered stream lines | 16 MiB, 256 KiB, 64, 64 |
| `NtfyClient.requestDeadline`, `SyncEngine.serverDeadline`, `OutboxSender.defaultSendDeadline` | 60 s, 120 s, 30 s |
| `SyncEngine`: polls in one catch-up, messages stored at a time | 4, 500 |
| `AttachmentStorage.freeSpaceFloor` | 1 GB |
| `StoredMessageLimits`: body, title, tags, actions and the rest | 32 KiB, 1 KiB, 20, 8 |
| `NtfyAccount`: entries, name length | 500, 128 |
| `AlertedMessages.limit` (each topic, #119), `keptAfterRemoval` | 1,000, 30 days |
| `MessageListModel.fetchLimit` | 500 |

Already stated in a test, so left out: the 10,000 message cap, the 5 GB of attachments (through its
message), the 1 MiB line, 20,000 poll lines, the
reconnect backoff, and the limits on drawn markdown, image size and an action's answer.

## Where a note and the code disagreed

In each case the code was right and the note was old. Eric agreed on 2026-12-22, and the notes were
corrected with this one.

| Note | It says | The code, or a later note |
|---|---|---|
| 12, "Background refresh" | A run "doesn't download attachments" | It awaits the downloads, last (#33). Note 20 says so |
| 27's table, and 33 | A single message is read up to 1 MiB | 256 KB since #105 (`NtfyClient.messageBodyLimit`, note 66) |
| 12, "Background refresh" | Catch-up, prune, keep-fresh | Queued clears and deletes also go out, after catch-up (#28, #42) |
| 03 and 07, "What's there" | `SidebarPreferences.swift` and `MessagePreferences.swift` | Both became `AppSettings` in #9 (note 08) |
| 07, "For later issues" | Folding the two is still to do | Done, as above |
| 11, "Targets" | The extension compiles 23 of the app's files | 36, plus the emoji table |
| 11, "Registration" | Permission is asked for at launch | After the welcome, on a first launch (#13, note 12) |
| 14's menu table | No Delete, Mute, Topic ▸ Mark All as Read or Window ▸ Pondping | All four exist (#42, #40, #62, #36) |

## Threat model

No invariant looks unprotected, and nothing in `THREAT-MODEL.md` or its scripts was changed. **I19 and I20
were thinner than they looked.** Their tests pin what the confirmation says and what the request contains,
but that a tap alone sends nothing rested on a `tap-rule` comment. `MessageFlowTests` now tests it (16).

## Every decision

"Pinned" names the suite that fails. A number in brackets is the item in the ranked list.

### Principles and packaging (#20, 00, 04, 34)

| Decision | Code | Status |
|---|---|---|
| No package dependencies (#20) | project file | Pinned: `check-threat-model.sh`, G2 |
| No iCloud (#20) | `Models.swift` | Pinned: `check-decisions.sh` |
| The relay gets a hash, a token and nothing else (#20) | `RelayClient` | Pinned: `PushRegistrarTests`, `HostileServerTests` |
| ntfy.sh topics never go to the relay (#20, #85) | `RelayTargets` | Pinned: `RelayTargetsTests`, `NtfyServerTests` |
| Sandbox and hardened runtime (#2) | project file | Pinned: `check-threat-model.sh`, I25 |
| Entitlements of the app and extension (#2, #12) | `.entitlements` | Pinned: `check-decisions.sh` |
| Unit tests run serially (#2) | `Pondping.xctestplan` | Not testable: a test can't see how its plan runs it |
| Gentle test runs and one worker (#5) | `run-tests.sh` | Not testable: a measurement, not behaviour |
| Build date stamped on every build (#61) | project file | Partly pinned (32): the row exists |

### Client, store and sync (01, 02, 05, 19, 25)

| Decision | Code | Status |
|---|---|---|
| Topic hash from the base URL as written (#3) | `NtfyTopicHash` | Pinned: `NtfyServerTests` |
| Address normalising keeps an explicit port (#3) | `NtfyServerURL` | Pinned: `NtfyServerTests` |
| Lenient decoding (#3) | `NtfyMessage` | Pinned: `NtfyMessageTests` |
| Keychain: shared group, after first unlock, never migrated (#3) | `NtfyCredentialStore` | Pinned: `NtfyCredentialStoreTests`, and `check-decisions.sh` for the group |
| Reconnect from the last id, with backoff (#3) | `NtfySubscription` | Pinned: `NtfySubscriptionTests` |
| 90 s idle timeout on the stream (#3) | `NtfyClient` | Pinned: `NtfySubscriptionTests`, `SettledValuesTests` |
| Store work runs off the main thread (#56) | `SwiftDataStore` | Pinned: `StoreThreadingTests` |
| The extension's fetch never moves the sync marker (#4) | `upsert` | Pinned: `MessageStoreTests`, `PushHandlerTests` |
| Two processes don't duplicate a row (#4) | `SwiftDataStore` | Pinned: `SharedStoreTests` |
| Re-delivery keeps read state and the local file (#4) | `upsert` | Pinned: `MessageStoreTests` |
| Autosave off (#4) | `SwiftDataStore` | Unpinned (36) |
| The stream opens before the catch-up (#6) | `SyncEngine` | Pinned: `SyncEngineTests` |
| 401 stops a server, 403 only a topic (#6) | `SyncEngine` | Pinned: `SyncEngineTests` |
| A refused marker is polled again without it (#58) | `SyncEngine` | Pinned: `SyncEngineTests` |
| Streams stop on `.background`, not `.inactive` (#6) | `RootView`, `AppEnvironment` | Pinned: `AppWiringTests`, `check-decisions.sh` |
| Plain HTTP only on local networks (#6, #51) | app Info.plist | Pinned: `AppTransportSecurityTests` |
| Add Server tests the connection first (#6) | `AddServerView` | Partly pinned: `checkAccess` failing is, the button isn't |
| Keychain before the server row (#6) | `SubscriptionManager` | Pinned: `SubscriptionManagerTests` |
| A refused topic isn't added; an unreachable server doesn't stop it (#6) | `SubscriptionManager` | Pinned: `SubscriptionManagerTests`, `NtfyLinkTests` |
| Reads sync by default, and a server's clear isn't echoed (#28) | `ReadSync`, `OutboxSender` | Pinned: `ReadSyncTests` |
| Sync Deletes is off by default (#42) | `AppSettings` | Pinned: `AppSettingsTests` |
| Undo, not a confirmation, for delete (#42) | `MessageDeleter` | Pinned: `DeleteTests` (UI), `DeleteMessageTests` |
| Undo window and retry delays (#28, #42) | two constants | Pinned: `SettledValuesTests` |
| Leaving the app commits a delete (#42) | `AppEnvironment` | Pinned: `AppWiringTests` |
| Retention and Delete All Read never delete on the server (#42) | `deleteAllRead`, `prune` | Pinned: `TombstoneLifecycleTests`, by its exact count |
| No full swipe (#42) | `MessageListView` | Pinned: `DeleteTests` (UI) |

### Sidebar, list, detail and reading (03, 06, 07, 08, 14, 16, 23, 24, 43)

| Decision | Code | Status |
|---|---|---|
| Sort order, hide read, the selected topic stays (#5) | `SidebarModel` | Pinned: `SidebarModelTests` |
| Restoring the scope, or the launch state if it's gone (#5, #6) | `ReadingSession`, `RootView` | Pinned: `ReadingSessionTests`, `PriorityInboxTests`, `NavigationTests` (UI) |
| `columnVisibility = .all` (#5) | `RootView` | Unpinned (35) |
| A message's `icon` is never fetched (#5) | none | Pinned: `check-decisions.sh`, for `AsyncImage`; `check-network-rules.sh` for the rest |
| Images in markdown are never loaded (#7) | `MarkdownDocument` | Pinned: `MarkdownDocumentTests` |
| Line breaks, escaped bodies, aligned columns (#29, #31) | `MarkdownDocument` | Pinned: `MarkdownDocumentTests`, `EscapedMarkdownTests` |
| Nothing nested past 40 columns is parsed (#120) | `MarkdownDocument` | Pinned: `MarkdownLimitsTests`, `DecodeLimitsTests` |
| Rows are built off the main actor, in one place (#104, #120) | `MessageRow` | Pinned: `MarkdownLimitsTests`, `MenuBarTests`, `check-decisions.sh` |
| Opening marks read and keeps the row in the list (#7) | `MessageListModel` | Pinned: `MessageListModelTests`, `MessageFlowTests` (UI) |
| Pane 2's Mark All asks first (#7, #35) | `MessageListView` | Pinned: `MessageFlowTests` (UI) |
| An `http` action asks first (#7) | `MessageDetailView` | Pinned: `MessageFlowTests` (UI) |
| The detail closes when its message goes (#6) | `MessageDetailView` | Partly pinned (23) |
| The marker only moves forward, in server time (#8) | `LastReadMarker` | Pinned: `LastReadMarkerTests` |
| The divider is frozen for a visit; a sync reload doesn't scroll (#8) | `MessageListModel` | Pinned: `LastReadMarkerTests`, `LastReadTests` (UI) |
| Seen means 60% on screen, after the reader scrolls (#8, #16) | `RowFrameTracker`, `MessageListView` | Pinned on the Mac: `MacKeyboardSupportTests`. iOS is (34) |
| Leaving the app doesn't end a visit; Back shows the closed row (#8) | `RootView`, `MessageListView` | Unpinned (27) |
| Setting defaults and saving (#9) | `AppSettings` | Pinned: `AppSettingsTests`, `SettledValuesTests` |
| Mark Read When Opened leaves the marker alone (#9) | `MessageDetailView` | Partly pinned (22) |
| The feedback email fills in only a subject (#76) | `AppContact` | Pinned: `AppContactTests` |
| The privacy policy's address (#78) | `AppContact` | Unpinned (33) |
| Closing the Mac window doesn't quit, and the arrow and letter keys (#16) | `AppDelegate`, `MessageListView` | Pinned: `MacKeyboardTests` (Mac UI) |
| No bare-key or destructive shortcuts (#16) | `AppCommands` | Pinned: `check-decisions.sh` |
| The Dock badge follows reading (#16) | `RootView` | Partly pinned: only the quick action's path |
| Reloads are coalesced (#17) | `CoalescedReload` | Pinned: `CoalescedReloadTests` |
| Labels for VoiceOver, and the accessibility audit (#17) | views | Pinned: `AccessibilityTests` (UI), `SidebarModelTests` |
| Paging: 500 rows, the top row holds its place (#23) | `MessageListModel` | Pinned: `MessagePagingTests`, `SettledValuesTests` |
| Priority inboxes: off by default, muted topics left out (#41) | `AppSettings`, the store | Pinned: `PriorityInboxTests` |
| Sidebar Mark All as Read: no confirmation, muted included (#62) | `SidebarModel` | Pinned: `SidebarMarkAllReadTests` (unit and UI) |

### Attachments and retention (09, 10, 20, 37, 39, 48, 62)

| Decision | Code | Status |
|---|---|---|
| External files wait for a tap (#10) | `AttachmentPolicy` | Pinned: `AttachmentPolicyTests` |
| Credentials only to the added origin's file route (#10, #68) | `AttachmentPolicy` | Pinned: `AttachmentPolicyTests`, `PushAttachmentLoaderTests` |
| Size, Wi-Fi, total and free-space limits (#10, #71) | `AttachmentPolicy` | Pinned: `StorageCapTests`, `AttachmentPolicyTests`, `SettledValuesTests` |
| The extension keeps every type, up to 5 MB (#33) | `PushAttachmentLoader` | Pinned: `PushAttachmentLoaderTests` |
| Background refresh downloads, last (#33) | `AppEnvironment` | Pinned: `AppWiringTests` |
| The queue is paged, and orphans swept (#82) | `AttachmentDownloader` | Pinned: `AttachmentDownloaderTests` |
| No leftover temporary files (#101) | downloader, extension | Pinned: `AttachmentLeftoversTests`, and `check-decisions.sh` for the extension calling it at start |
| Never is the default, and deletes nothing (#11) | `RetentionRules` | Pinned: `MessageCapTests`, `RetentionTests` |
| Unread is kept by default (#11) | `RetentionRules` | Pinned: `RetentionTests` |
| Pickers apply on close; Delete All Read asks first (#11) | `SettingsView` | Pinned: `RetentionTests` (UI) |
| Pruning before the sweep, at launch (#11) | `AppEnvironment` | Unpinned (25) |
| The 10,000 cap, read messages first (#52) | `SwiftDataStore` | Pinned: `MessageCapTests` |

### Push, notifications and critical alerts (11, 12, 13, 17, 18, 21, 22, 53, 55, 67)

| Decision | Code | Status |
|---|---|---|
| Register on a difference, retry, unregister with an empty set (#12, #37) | `PushRegistrar` | Pinned: `PushRegistrarTests` |
| Register with APNs whatever the permission (#12) | `PushRegistrar` | Unpinned (14) |
| Muted topics don't register or count in the badge (#12, #40) | `RelayTargets`, the store | Pinned: `RelayTargetsTests`, `PushHandlerTests` |
| Priority to loudness (#12) | `PushNotificationContent` | Pinned: `PushNotificationContentTests` |
| Settings mirrored to the extension (#12) | `ExtensionPreferences` | Pinned: `ExtensionPreferencesTests` |
| The extension's calls around the handler (#12, #13) | `NotificationService` | Pinned: `check-decisions.sh`. Its timeouts are pinned by script, I13 |
| APNs environment read from the profile (#24) | `RelayClient` | Pinned: `ExtensionMemoryTests` |
| The Mac extension's subsystem (#27) | macOS plist | Pinned: `check-decisions.sh` |
| Which button or tap means what (#13) | `NotificationRouter.event` | Pinned: `NotificationActionsTests` |
| Cold-start taps are kept (#13) | `NotificationRouter`, `AppDelegate` | Pinned: `AppWiringTests`, `check-decisions.sh` |
| What each response does (#13) | `AppEnvironment.handle` | Pinned: `AppWiringTests`, `NotificationTapTests` (UI) |
| The delegate's form, and what shows in front (#13, #25) | `NotificationRouter` | Partly pinned (15) |
| Dismissing doesn't mark read; reading clears the notification (#26) | `DeliveredNotifications` | Pinned: `NotificationActionsTests`, `DeliveredNotificationsTests` |
| Background task identifiers (#11, #13) | app Info.plist | Pinned: `SettledValuesTests`, on iOS |
| Refresh stops when iOS says so (#89) | `BackgroundRefresh` | Pinned: `BackgroundRefreshTests` |
| Asking for the next refresh first (#89) | `PondpingApp.swift` | Unpinned: a source check could cover it |
| Re-register after 7 days (#13) | `PushRegistrar` | Pinned: `PushRegistrarTests`, `SettledValuesTests` |
| The welcome shows once, and a link's server finishes it (#13, #110) | `AppEnvironment` | Pinned: `WelcomeTests`, `OnboardingTests` (UI) |
| Critical only for opted-in topics' priority 5, any doubt means no (#15) | `CriticalAlerts` | Pinned: `CriticalAlertsTests` |
| Critical alerts: permission, and what drops an opt-in (#15) | `AppEnvironment` | Pinned: `AppWiringTests`, `check-decisions.sh` |
| At most 200 topics, the relay's limit (#12) | `RelayTargets` | Pinned: `RelayTargetsTests`, `SettledValuesTests` |
| A new relay replaces the old one (#85) | `PushRegistrar`, `SettingsView` | Partly pinned: `PushRegistrarTests`. The call from Settings is (39) |
| A push alerts once, and what the record forgets is never critical (#106, #119) | `AlertedMessages`, `SwiftDataStore` | Pinned: `ReplayedPushTests`, `check-decisions.sh` |
| Menu bar extra's contents and login toggle (#21) | `MenuBarModel` | Pinned: `MenuBarTests` |
| Services start with no window (#21) | `AppDelegate` | Unpinned (26) |
| The app is hidden when opened at login (#21) | `AppDelegate` | Not testable: needs a real login |
| The icon's Mark All as Read (#94) | `QuickAction` | Pinned: `QuickActionTests` (unit and UI) |

### Links, accounts and the tip jar (15, 44, 45, 54, 57)

| Decision | Code | Status |
|---|---|---|
| Which links parse, and where each goes (#14) | `NtfyLink`, `LinkDestination` | Pinned: `NtfyLinkTests` |
| Nothing is added before a tap (#14) | `RootView` | Pinned: `LinkTests` (UI), I22 |
| Tips: product IDs, hidden with nothing to sell (#65) | `TipStore` | Pinned: `TipStoreTests`, `TipJarTests` (UI) |
| The `.storekit` file stays out of the app (#65) | `PondpingTests/` | Unpinned (31) |
| The real purchase sheet (#65) | StoreKit | Not testable: the system's own sheet |
| Import only what's ticked, never a new server (#79) | `SubscriptionManager` | Pinned: `AccountImportTests`, `ServerFlowTests` (UI) |
| Subscribing doesn't wait for messages (#91) | `SyncEngine.didSubscribe` | Pinned: `SyncEngineTests`, `AccountImportTests` |
| A sign-in stays with its server (#96) | `AddServerForm` | Pinned: `AddServerFormTests`, `SubscriptionManagerTests` |
| Cancel, and fields locked during a test (#96) | `AddServerView` | Partly pinned (24) |

### Hostile servers and audit fixes (26 to 69)

| Note | Decision | Status |
|---|---|---|
| 26, 33 | Numbers are clamped, reads bounded | Pinned: `NetworkNumbersTests`, `HostileServerTests`, `check-network-rules.sh` |
| 27 | Response size limits | Pinned: `NtfyClientTests`, `SettledValuesTests` |
| 28, 42, 65 | Markdown limits | Pinned: `MarkdownBacktrackingTests`, `DecodeLimitsTests`, `MarkdownLimitsTests` |
| 29 | A reported `base_url` counts only on the added origin | Pinned: `NtfyServerTests`, `HostileServerTests` |
| 30 | Redirects stay on the origin | Pinned: `HostileServerTests` |
| 32 | Quick Look loads nothing remote | Not testable: Apple's behaviour, on the `MANUAL` list |
| 35, 36 | The threat-model check itself, and the planted-bug review | Not testable here: a process, not app behaviour |
| 38 | Floods | Pinned: `NtfySubscriptionTests`, `CoalescedReloadTests`, and `check-decisions.sh` for the 1 s gap on the extension's signal |
| 39 | Stored message and storage limits | Pinned: `StorageCapTests`, `SettledValuesTests` |
| 40 | Cap ties and outbox order | Pinned: `MessageCapTests`, `ReadSyncTests` |
| 41, 58 | Sessions keep nothing | Pinned: `PrivateSessionTests`, `MessageTextTests`, `check-network-rules.sh` |
| 46 | Image depth counts towards the limit | Pinned: `DecodeLimitsTests` |
| 47, 64, 72 | A slow server delays no other, and refresh shares its time (#114) | Pinned: `ServerLanesTests`, `ServerTimeTests`, `HostileServerTests`, `SettledValuesTests` |
| 49 | Deleted messages stay deleted | Pinned: `TombstoneLifecycleTests` |
| 50 | A cutoff for each topic, in pages | Pinned: `MarkAllReadBoundsTests` |
| 51, 63, 81 | Moving relays, a slow relay, and a record for each | Pinned: `PushRegistrarTests`, `SlowRelayTests`, `RelayRecordsTests` |
| 52, 59 | Reordered text and shown hosts | Pinned: `ReorderedTextTests`, `NtfyServerTests`, `AttachmentStatusTextTests` |
| 56 | An `http` action does what its confirmation says | Pinned: `MessageTextTests` |
| 60 | Late events don't override newer ones | Pinned: `SequenceOrderTests`, `AppWiringTests` |
| 61 | The sync marker never passes a gap | Pinned: `SyncMarkerTests`, `MissedMessagesTests` |
| 66 | Responses that cost too much | Pinned: `BoundedWorkTests`, `SettledValuesTests` |
| 68 | Settings from their own domain | Pinned: `SettingsStoreTests`, `check-decisions.sh` |
| 69 | "Slow to respond" | Pinned: `SlowCatchUpTests`, `SettingsTests` (UI) |

`server-setup.md` is instructions for server admins, with nothing in the app to pin.
