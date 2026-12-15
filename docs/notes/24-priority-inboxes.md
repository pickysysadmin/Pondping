# Priority inboxes (#41)

Optional inboxes under **Unread** in the sidebar, one per ntfy priority, so a reader can
triage the most urgent messages without searching Unread or going topic by topic.

## What it is

- **Five toggles in Settings**, in a "Priority Inboxes" group: Urgent (5), High (4),
  Default (3), Low (2) and Min (1). All are off by default and there's no master switch.
  The feature is off when all five are, and the sidebar is then exactly as it was.
- **ntfy's own names.** No inbox is called "Critical". In Pondping that word means
  Critical Alerts (#15), which are opted into per topic and promised to Apple
  (`13-critical-alerts.md`).
- **They behave like Unread.** An inbox holds that priority's messages from every topic,
  with the same Unread/All filter, mark-read actions and count, and a topic label on each
  row. Like Unread, an inbox has no last-read divider, because the marker is per topic.
- **Sidebar rows** sit in Unread's section, Urgent first, each with `PriorityBadge`'s
  symbol and colour (`Palette.urgent` and `Palette.high` for 5 and 4), and a VoiceOver
  label such as "Urgent, 3 unread". Default has no badge on a message, so its row uses
  `minus` to stay in line with the others.
- **Mac:** the rows are ordinary rows in the sidebar `List`, so the keyboard reaches them
  as it reaches Unread (#16). The Settings group is the same view in the Mac's Settings
  window. The menu bar extra (#21) is unchanged.

## Decision: muted topics

The issue left one question open: do muted topics (#40) appear in priority inboxes?
Decided with Eric on 2026-12-14: **a sixth toggle, "Include Muted Topics", off by
default.**

- Off (the default): an inbox and its count leave muted topics out, because a muted
  topic's Urgent messages turning up in an Urgent inbox would undo the mute.
- On: they're included, for a reader who mutes to silence notifications but still wants
  to triage everything in one place.
- **Unread is unchanged.** It counts and lists muted topics whatever the toggle says, as
  `02-persistence.md` describes. A muted topic's own list still shows its messages.
- The toggle is disabled while every inbox is off.

`PriorityInboxTests.mutedTopicsRule` (unit) and
`PondpingUITests/PriorityInboxTests.testUrgentAndHighShowTheirUnreadMessages` pin it.

## How it's built

| Where | What |
|---|---|
| `Features/Subscriptions/PriorityInbox.swift` | The five inboxes: names, symbols, the scope, and the stored form ("5,4") |
| `Persistence/Snapshots.swift` | `MessageScope.priority(Int)`, `spansTopics`, and `MessageQuery.includesMutedTopics` |
| `Persistence/Stores.swift`, `SwiftDataStore.swift` | `unreadCount(priority:includingMuted:)` and `markAllRead(in:includingMuted:through:)` |
| `Features/Settings/AppSettings.swift`, `SettingsView.swift` | `priorityInboxes`, `priorityInboxesIncludeMuted`, and the Settings group |
| `Features/Subscriptions/SidebarModel.swift` | One count per enabled inbox in `load()`; `contains(.priority)` follows the settings |
| `App/RootView.swift` | `fallback(from:)`, reloads when the settings change |

- **The store resolves "muted" itself.** It fetches the muted subscription ids in its own
  context and adds `!muted.contains(subscriptionID)` around the scope's predicate, only
  when there's something to leave out. The list and the sidebar then can't disagree with
  each other, or with a mute that has just landed.
- **The scope is an `Int`, not `PriorityInbox`.** The store trades in what it stores, and
  `PriorityInbox` (a UI notion) stays out of the files the extension compiles.
- **Counts are separate from `unreadCounts()`.** That call also feeds the badge, the menu
  bar extra and the extension, which would pay for inboxes they never show. The sidebar
  makes one count per enabled inbox and none with every toggle off.
- **Mark all read in an inbox moves a topic's marker only as far as that priority's
  newest message.** Moving it to the topic's newest, as Unread does, would put the topic's
  unread messages at other priorities behind the marker, as if read.
- **Falling back.** Turning off the selected inbox selects Unread, which held every message
  it did. A restored session that names an inbox that's now off restores Unread too, and
  rewrites the session. A topic that has gone still falls back to the launch state (#6).
  `ReadingSession` stores an inbox as `priority:<n>`, and only 1–5 decode.
- **Changing a setting reloads.** `RootView` reloads the sidebar when the inboxes or the
  muted toggle change, and the list too for the muted toggle. Muting a topic already
  reloads both panes through `didChangeStore()`.

## Performance

- **Index `[priority]`, not `[priority, isRead]`.** With `isRead` in it, every read-state
  change updates one more index. Marking 7,500 read is already the slowest measured path.
- **No new `VersionedSchema`.** An index isn't part of an entity's version hash. That was
  checked with Core Data's `entityVersionHashesByName` on an entity with and without a
  fetch index: the hashes matched. So the store opens as before in the app and the
  extension. *Not verified:* whether Core Data adds the new index to an existing store
  whose hash matches. If it doesn't, existing installs run the inbox queries without it.
  That's still fast at 10,000 messages (an inbox page is about the cost of the Unread
  page), so it costs speed, not correctness.
- **One predicate per kind of scope.** The first version added an
  `(anyPriority || priority == p)` term to every message predicate. The topic page went
  from 20.8 ms to 31.7 ms on the iPhone simulator, and reloading 4 pages from 58 ms to
  83 ms. Unread and a topic now keep exactly the predicates they had before, and both
  numbers are back (20.7 ms and 62.5 ms).
- **New baselines**, 2026-12-14, in `PondpingTests/PerformanceTests`:

  | | iPhone 17 simulator | Mac |
  |---|---|---|
  | priority inbox counts (all 5) | 4.1 ms | 2.1 ms |
  | Urgent inbox page (500) | 11.4 ms | 15.4 ms |
  | the same, a muted topic left out | 11.5 ms | 15.4 ms |

  "mark 7,500 read" ran about 1.6× its November baseline on both platforms, but also on
  unchanged `main` that afternoon (3.74 s against 2.4 s), so that's drift in the machine,
  not this change. It's well inside the 4× ceiling.

## Fixture

The UI-test fixture now has unread messages at every priority. Indices 4, 10 and 11 of
each topic (mod 12) are priorities 4, 2 and 1. Outside the muted "ci-builds", the unread
messages at 5 are 6 and at 4 are 4. With it, they're 7 and 5. Unread's 38 is unchanged.
