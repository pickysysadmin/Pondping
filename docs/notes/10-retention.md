# Retention and auto-prune (#11)

These decisions were made on 2026-11-27 while adding retention.

Messages and downloaded attachments now delete themselves on a schedule the reader
picks, as in the ntfy web app. Nothing is deleted until a schedule is chosen.

## What's there

| File | Contents |
|------|----------|
| `Persistence/Retention.swift` | `MessageRetention` (Never, 1 day … 1 year), `AttachmentRetention` ("Same as Messages", 1 day … 3 months), and `RetentionRules`, the value the store applies with an injected `now` |
| `Sync/RetentionPruner.swift` | When pruning runs: the hourly throttle, "a rule changed", Delete All Read, the iOS `BGProcessingTask` request and the Mac's `NSBackgroundActivityScheduler` |
| `Features/Settings/StorageUsage.swift` | `TopicStorageUsage`: message count and attachment bytes per topic |

The store's `prune(olderThan:now:)` became `prune(_ rules:now:)`. It gained
`deleteAllRead()` and `messageCounts()`, and `setRetentionOverride` now takes a
`MessageRetention?`. `AttachmentPolicy.decide` and `AttachmentState.resolve` take an
`isAgedOut` flag. `AttachmentFiles` gained `sizeBySubscription()`, and `AppSettings`
gained `messageRetention`, `attachmentRetention` and `keepsUnread`.

## Decisions

**The default is Never.** The issue didn't name one. The app kept everything before
#11, architecture principle 3 says messages prune "on a schedule you choose", and a
default that deletes can't be undone. Pondscroll defaults to a month, but it's a cache
of a server that still has the articles. Here, ntfy's server cache is gone after 12
hours, so the device holds the only copy.

**"Never" means never delete**, as in ntfy. It's the opposite of Pondscroll's
`RetentionPolicy.never` ("drop read articles at the next sync"). The pickers are labelled
the way ntfy's web app labels them, **Delete Messages After**, because "Keep Messages:
Never" would read as "keep nothing".

**No schema change.** `Subscription.retentionOverrideDays` (from #4) holds the override
as the day count, with `-1` for Never and nil for "use the app-wide setting".
`MessageRetention(storedDays:)` snaps any other number to the nearest case, with ties
going to the longer window. Negative values read as Never. #4 used to clamp negatives
to 0 ("delete all read"), and only one direction can be undone.

**Age is the server's `time`**, as #4 decided. The cutoff is strict: a message exactly
at the boundary survives.

**Keep Unread Messages is on by default.** With it on, nothing unread is pruned, and
that includes an unread message's attachment. With it off, unread messages age out
like read ones. The last-read marker keeps its time either way (#8).

**Attachments: "Same as Messages", or a shorter fixed period.** The attachment cutoff
applies to every topic, **including one whose override is Never**. Being able to shed big
files without losing the message is the point of the separate setting. A longer
attachment period changes nothing, because a file never outlasts its message. A pruned
attachment clears `attachmentLocalPath` and keeps the row and its URL.

**A pruned file isn't fetched back.** The download queue is "path is nil and not expired"
(#10), so without a guard the next sweep would download the file again while the server
still had it. `AttachmentPolicy.decide` skips with `.agedOut` when
`RetentionRules.attachmentHasAgedOut` says so. The detail shows "Removed from this device
by your attachment retention setting. The server still has it.", and offers Download.
A tap fetches the file, and the next prune removes it again. Once the server's copy has
expired too, the state is `.removed`, which has no button and doesn't say "Expired …
it wasn't downloaded", because it was downloaded.

**When pruning runs:**

| Trigger | What runs |
|---|---|
| Launch | `prune()`, before the attachment sweep, so the sweep doesn't fetch a file that's about to go |
| `scenePhase == .active` | `pruneIfDue()`: at most once an hour |
| Settings closes | `pruneIfDue()`. A changed rule clears the throttle, so it runs |
| A topic's "Delete Messages After" menu | Applies straight away: a menu pick is one deliberate choice |
| iOS and iPadOS in the background | `BGProcessingTask` `ca.pickysysadmin.Pondping.prune`, requested about 24 hours out each time the app goes to the background, handled by SwiftUI's `.backgroundTask(.processingTask(_:))` (new in 27) |
| macOS | `NSBackgroundActivityScheduler`, hourly while the app runs. **`BGTaskScheduler` doesn't exist on native macOS** (Apple's doc JSON lists iOS, iPadOS, Mac Catalyst, tvOS and visionOS) |

**Settings pickers apply on close, not on the pick**, as in Pondscroll's `applyRetention`:
someone stepping through the menu shouldn't lose a year of messages to a value they only
passed over.

**`BGProcessingTask`, not `BGAppRefreshTask`.** Pruning is maintenance with no network,
and app refresh is #13's for polling. `Pondping-Info.plist` carries
`BGTaskSchedulerPermittedIdentifiers` and `UIBackgroundModes: processing`. macOS ignores
both. `BGTaskScheduler.submit` is deprecated in iOS 27, so the request goes through
`submitTaskRequest`. Its errors (the simulator, Background App Refresh off) aren't shown,
because the foreground prune covers both.

**Settings: Storage, Retention, Usage.** #10's Storage section keeps the download rows.
Retention has the two pickers and the toggle. Usage has the attachment total and
**Delete All Read Now**, and **Usage by Topic** follows as its own section: message
count, plus attachment size when there is one. It started as a `DisclosureGroup`, but
the group's accessibility identifier overrode its rows' own, and with a handful of
topics there's nothing worth collapsing. That one asks first, then deletes every read message in every
topic, whatever its age or override, along with its files. Messages are counted, not
measured, because they share one SwiftData file and a message is a few hundred bytes. The
#10 note had retention going under the attachment rows. One section with three footers'
worth of text read badly, so it's split up.

**Topic override:** the sidebar topic's context menu has a **Delete Messages After**
submenu. Its "Default (…)" entry names the current app-wide value.

## Tests

- `RetentionTests` (unit), everything at `TestDate.reference`, with the clock moved by hand:
  - cutoffs, stored-day mapping, overrides (including Never);
  - Keep Unread on and off, the boundary, the clock moving forward;
  - a file going with its message, attachments pruned early while their messages stay;
  - attachments shed under a Never override, Delete All Read, message counts.
- `RetentionPrunerTests`: the hourly throttle and `rulesDidChange`, every removal
  handed to `didRemove`, no reload for an empty prune, and Delete All Read.
- `RetentionDownloadTests`: **the second acceptance case end to end**:
  - a downloaded file is removed by a one-day attachment setting while its message stays;
  - the next sweep doesn't fetch it again, a tap does;
  - once the server's copy expires, the state is `.removed`.
- `RetentionSettingsTests`: the defaults, a relaunch round trip, unknown stored values.
- `RetentionTests` (UI):
  - a one-day setting prunes Backups' six old read messages when Settings closes, and
    leaves `home-alerts-k9` alone;
  - Delete All Read Now then takes its three read ones, and the unread count stays 38;
  - the sidebar's per-topic override prunes on the pick.

## For later issues

- **#12:** the NSE doesn't prune. Retention lives in `.standard` `UserDefaults`, like
  the attachment policy, so if the extension ever needs it, the same App Group move
  applies.
- **#13:** a `BGAppRefreshTask` for polling can call `environment.pruner.pruneIfDue()`
  after its poll. Add `fetch` to `UIBackgroundModes` and its identifier to
  `BGTaskSchedulerPermittedIdentifiers` in `Pondping-Info.plist`, next to #11's
  `processing` and `ca.pickysysadmin.Pondping.prune`.
- **#16:** check the Mac by hand:
  - the topic context menu's submenu and the Settings pickers;
  - that `NSBackgroundActivityScheduler` fires (`log stream --predicate 'subsystem == "com.apple.xpc.activity"'`).
- **#17:**
  - VoiceOver reads a Usage by Topic row as one label (title, host, summary). It's set
    by hand: with `.combine` the Mac dropped the summary, because AppKit exposes no
    `accessibilityValue` on the plain element a row becomes;
  - check it with the rotor, and time `messageCounts()` and `sizeBySubscription()` with a
    large store, since both run when Settings opens.
