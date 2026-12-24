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
**Delete All Read Now**, and between them a **Usage by Topic** row opens a page with one
row per topic: message count, plus attachment size when there is one. It started as a
`DisclosureGroup`, but the group's accessibility identifier overrode its rows' own, and
then as an inline section, which pushed About a long scroll away for someone with thirty
topics. #63 made it a page, always, with no threshold (see below). Delete All Read Now asks first, then deletes every read message in every
topic, whatever its age or override, along with its files. Messages are counted, not
measured, because they share one SwiftData file and a message is a few hundred bytes. The
#10 note had retention going under the attachment rows. One section with three footers'
worth of text read badly, so it's split up.

**Usage by Topic is pushed (#63).** It's a list you go into and back out of, so it's
pushed, not a sheet like Acknowledgements. Settings sits in a `NavigationStack` on both
platforms: `SettingsSheet`'s on iOS and iPadOS, and one added around `SettingsView` in
the Mac's `Settings` scene. Pondscroll's Settings pushes nothing, so there was nothing to
copy. `UsageByTopicView` measures in its own `.task`, every time it appears, so it's
current after Delete All Read Now without anything passed down, and opening Settings no
longer counts every topic's messages. The row shows when the sidebar has any topic,
which is already loaded. UI tests reach it through `UITest.openUsageByTopic` and
`leaveUsageByTopic`. On the Mac the Settings window centres its toolbar, so the
system's back arrow sat alone mid-title-bar. The page hides it there and draws a
"‹ Settings" button at its top left instead (also ⌘[), which Eric preferred to a Close
button.

**Topic override:** the sidebar topic's context menu has a **Delete Messages After**
submenu. Its "Default (…)" entry names the current app-wide value.

## The per-topic cap (#52)

Added on 2026-12-16, from security audit finding F-018cce404b. With the default of
Never, nothing bounded how many messages a publisher could make the shared App Group
store keep, and search fetched every row in scope into memory. ntfy's visitor rate
limit was the only bound.

**A topic keeps about its newest 10,000 messages, whatever its retention.**
`RetentionRules.defaultMessagesPerTopic`. That's the size #23 measured paging at (about
60 ms a page), a few MB of store, and years of a normal topic.

**Read messages go first, then unread ones, even with Keep Unread Messages on.** Eric's
call. A flood is all unread, so a cap that spared unread messages would bound nothing.
That breaks Keep Unread's "nothing unread is deleted", so it's said in two places:

- The Retention footer: "Whatever these settings say, a topic keeps at most its newest
  10,000 messages: past that, the oldest go, read ones first, then unread."
- The older end of a topic's own list (`messages.topicLimit`), once its oldest message
  is loaded and the topic holds 10,000 or more: "Pondping keeps a topic's newest 10,000
  messages. Older ones are removed, even unread ones." Not under search, the Unread
  filter or an inbox, where the count isn't the topic's.

**How it trims.** `SwiftDataStore.trimRows` runs two passes of batch deletes by time,
without loading rows: the boundary is the time of the oldest read message that stays,
and everything read before it goes; if that wasn't enough, the same over every
message. The cutoff is strict, so messages sharing the boundary's second all survive the
batch delete; what's still over the limit then goes by row, oldest first by
`(time, ntfyID)`, so the topic ends at the limit exactly (#72, `40-outbox-and-cap-ties.md`).
Deleted rows get tombstones like any prune, which
is normally none: trimmed messages are older than the sync marker.

**When it runs.**

- `SyncEngine.apply`, after a batch or a streamed message stored anything new. The
  removal goes to `didRemove`, so attachment files go too.
- Every `prune`, after retention, for every topic, including one kept forever. That
  catches what the extension stored while the app was closed, and stores from before
  the cap. The extension doesn't trim: its memory is tight, and the relay's push limits
  bound what it adds between prunes.

**Bytes too (#71).** The cap counts messages; `39-storage-caps.md` bounds the bytes
each one keeps (a 32 KB body and capped fields), so a topic at the cap is at most about
600 MB, and caps attachment downloads at 5 GB in total.

**Search fetches in chunks** of 1,000 (`SwiftDataStore.searchChunkSize`), sorted by time
then id (since #117 the row's own, not ntfy's) so chunks can't overlap, and stops once it has its limit. Since #124 each
chunk starts after the last row of the one before, not at an offset, because other store work runs in between
(`80-shared-sequences.md`). All Topics isn't
capped by the per-topic limit, and a search for a common word used to load every row.

**Last read and paging.** The last-read marker keeps its time when its message is
trimmed (#8), as with any prune. Paging (#23) refetches a longer prefix, so rows trimmed
between pages leave no gap or duplicate.

## The sidebar's retention icon (#64)

A topic with its own Delete Messages After shows `clock.arrow.circlepath` on its sidebar
row, the way `bell.slash` marks a muted one.

- **The icon.** SF Symbols has no trash can with a clock. The nearest are `hourglass`,
  `timer` and `clock.badge.xmark`, checked in the system's `name_availability.plist` on
  2026-12-18. `clock.arrow.circlepath` is already the icon on the menu item that sets the
  override, so the row and its menu match (Eric's call).
- **When it shows.** Whenever an override is set, even one equal to today's default. An
  override doesn't follow later changes to the default, and the icon is how the reader
  knows that.
- **Order.** Bell, clock, then the problem triangle: the two settings first, then the
  problem. The style matches the bell (`.caption`, `Palette.tertiaryText`).
- **VoiceOver.** The icon is hidden, and the row's label says the same in the same order:
  "Backups, muted, deletes after 1 week, 18 unread". Never reads as "never deletes",
  since "deletes after never" sounds like a mistake.
- **Only topic rows.** Inbox and server rows have no override. The menu bar extra (#21)
  lists no topics with their mute icon, so it has nothing to add.
- **The fixture.** The muted "CI" topic (`ci-builds`) has a one-month override, so the
  accessibility audit at AX5 covers a row with both icons. A month is longer than
  anything the retention UI tests pick globally, so it only ever keeps more of that
  topic, and no test counts its messages. The Mac's measured contrast for that row
  (#22) still holds: the clock has the bell's colour.
- The Retention footer in Settings says that a topic with its own setting shows a clock.

## Tests

- `RetentionTests` (unit), everything at `TestDate.reference`, with the clock moved by hand:
  - cutoffs, stored-day mapping, overrides (including Never);
  - Keep Unread on and off, the boundary, the clock moving forward;
  - a file going with its message, attachments pruned early while their messages stay;
  - attachments shed under a Never override, Delete All Read, message counts.
- `MessageCapTests` (#52, named after F-018cce404b): read first, then unread, nothing
  under the cap, ties at the boundary, prune under Never with files and per topic, the
  last-read marker, search chunks, and sync trimming with the removal handed on.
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
  - the sidebar's per-topic override prunes on the pick, the row's label names it, and
    it's gone again after Default (#64).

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
    large store, since both run when Usage by Topic opens (#63; before, when Settings did).
