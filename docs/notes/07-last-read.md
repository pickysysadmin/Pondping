# Last-read marker (#8)

These decisions were made on 2026-11-27 while adding the marker, the divider,
the deep link and the message order.

## What's there

| File | Contents |
|------|----------|
| `Persistence/Stores.swift`, `SwiftDataStore.swift` | `lastReadMarker(for:)`, `advanceLastRead(to:)`, and `Subscription.advanceLastRead(to:)`, the one place the marker moves |
| `Persistence/Snapshots.swift` | `LastReadMarker` (id and server time) and `isNew(_:)` |
| `Features/Messages/MessageListModel.swift` | Visits, the frozen marker, `dividerMessageID`, `scrollRequest` (`MessageScrollTarget`), seen rows, `land(on:)` |
| `Features/Messages/MessageListView.swift` | The divider row, the `ScrollViewReader` landing, row visibility and scroll phase |
| `Features/Messages/MessagePreferences.swift` | `MessageOrder` and its stored preference. Gone since #9: the preference is in `AppSettings` (`08-typography-settings.md`) |
| `Features/Settings/SettingsView.swift` | A Reading section with Message Order |
| `App/AppEnvironment.swift`, `App/RootView.swift` | `open(subscription:messageID:)` and its handling |
| `App/UITestFixture.swift` | The `Reading` topic (`-PondpingUITestFixtureLastRead`) and `-PondpingUITestDeepLink <id>` |

## Decisions

**`lastReadAt` is the marker message's server time, not when it was set.** #4 wrote
it as the time of the mark-all. The divider needs the marker's position in time,
and it has to survive a prune deleting the marker message, so a lookup through
`lastReadMessageID` won't do. Nothing had shipped, so the column's meaning
changed rather than adding a column and a V2 schema. The pair now mirrors
`newestMessageID` / `newestMessageTime`.

**The marker is a position, not read state.** It only moves forward
(`Subscription.advanceLastRead(to:)` is the only writer, `markAllRead` included).
Marking a message unread leaves it alone, and messages older than it can still be
unread. "New" means `time > marker.time`. A message in the same second as the marker
counts as reached, because ntfy ids have no order to break the tie.

**What moves it:**
- **Opening a message** moves the marker to it. Opening the newest message jumps past
  older new ones, which stay unread (bold).
- **Seen rows.** These are rows at least 60% on screen. They count only once the reader has
  scrolled in this visit, and they're written when a scroll settles, the detail opens, the
  scope changes or the app goes to the background. The rule is "on screen" rather than
  "scrolled past", because in newest-first order the reader moves up from the divider
  and nothing scrolls past in the reading direction. The **scroll requirement** came out of
  the first iPad run. The iPad and Mac open on the global Unread view, and counting what
  it showed at launch moved Reading's marker past all its new messages before anything
  had been chosen.
- **Mark all read**, as before. It also refreezes the visit's marker, so the divider goes.

**Visits and the frozen divider.** A visit is one stay in one scope, from the first
load until the scope changes. The marker is read once when the visit begins, through a
serial queue of marker reads and writes (`markerQueue`), and the divider is drawn from
that copy for the whole visit. So the divider doesn't creep down as the reader goes,
and opening a message doesn't move it. The queue matters for the deep link. In one
update it ends the old visit (an advance), starts the new one (the freeze) and opens the
message (an advance), and the freeze has to land between the two writes.
Backgrounding doesn't end the visit, so a quick app switch doesn't jump the list.

**Where the divider goes.** It sits against the oldest new message: **below** it
newest-first (the label's arrow points up at the new messages) and **above** it
oldest-first. It's only drawn in a single topic (markers are per topic, so the Unread
view never has one), and only when the list has rows on both sides of it. Under the
Unread filter, every listed row is usually new, so there's no divider there.

**Landing.** A load lands only when one is owed: when a visit starts, the filter or order
changes, or a deep link arrives. Sync reloads never land, or a message arriving would yank
the list away from the reader. Targets, in order:
1. The deep-linked message, if it's listed.
2. The divider. Newest-first puts it 80% of the way down the screen, so the new messages
   fill the space above it. Oldest-first puts it at the top.
3. Without a divider, newest-first goes to the top. Oldest-first goes to the top while
   there's something new, and to the newest message when everything is behind the marker.

The view performs a request once (`performedScrollToken`), a turn after the rows
change. It reports `didLand` 300 ms later, so the rows on screen before the scroll have
reported themselves gone before anything counts as seen.

**The deep link: `AppEnvironment.open(subscription:messageID:)`.** This is for #13's
notification taps. `RootView` checks that the topic still exists, calls
`messageList.land(on:)`, selects the topic through `restoringScope` (as a restore does,
so `path` isn't emptied after the push), writes the scope to the session, and hands the
message to Pane 2 as `pendingMessageID`, so the detail opens. Behind the detail, the
list sits on that message with the divider from before the tap. Under the Unread
filter, a message that's already read is spliced in as the sticky row, so there's
something to land on.

**Message order** is a setting (Settings, Reading, Message Order), not a bar button.
The bar is already full, and #9 builds the text options. The store still fetches
newest-first with the 500-row limit, and the model reverses the rows, so oldest-first
shows the **newest 500** in time order, not the oldest 500. The setting goes
through `SettingsStoring`, in `AppSettings` since #9.

**On the Mac, rows are measured by frame and scrolls by offset (#16).** The first Mac
run found that neither API works in an AppKit-backed `List` on macOS 27. The test's
swipe only ever gave `onScrollPhaseChange` an `idle → idle`. `onScrollVisibilityChange`
reported all 50 rows of the topic as visible, including rows far off screen. #16
measured what does work: each row's `.global` frame from `onGeometryChange` follows
every scroll tick, and so does `onScrollGeometryChange`. So on macOS
`RowVisibilityTracking` feeds `RowFrameTracker`, which counts a row as on screen when
60% of it is inside the list's own frame, and `ScrollSettleTracking` treats an offset
change as the reader's scroll, with 250 ms of quiet as the settling. Only an offset
that moves while the content height, top inset and viewport stay put counts
(`ScrollSample`). The first try counted every move, and the launch's own moves (the
toolbar inset settling, the rows arriving) made the Unread view count as scrolled,
which moved every topic's marker past its new messages. See
`docs/notes/14-macos.md`.

**Back from the detail scrolls the closed message into view.** The Mac `List` comes back
at the top after a pop, and a deep link pushes the detail before its landing has
settled, so the Mac deep-link test found the list at the top. `revealClosedMessage`
scrolls to the closed row with no anchor, which scrolls only if the row is off screen,
so an iPhone, where the row is already on screen, doesn't move.

(Finding these took a debug overlay. On this machine, `log show` returned nothing from
the app under test, and macOS's app-data protection blocks reading the app's container,
even from an unsandboxed shell. A hidden `Text` whose accessibility value held the log,
printed by the UI test, worked. In #16, a `Logger` at `.notice` with `privacy: .public`
values did come back from `log show --predicate 'subsystem == "ca.pickysysadmin.Pondping"'`
on the Mac.)

**The divider is a `Text` and an `Image`, not a `Label`.** In a list row, the `Label`'s
title was squeezed to nothing and wrapped into a 280-point row with only the arrow
showing. The deep-link UI test checks the divider's height.

## Tests

- `LastReadMarkerTests` covers advancing in the store (newest wins, forward only,
  unknown ids skipped, read state untouched, mark-all never pulls the marker back, the
  marker survives a prune). It also covers the divider (placement, none without a
  marker, none when everything listed is new, frozen for the visit, cleared by
  mark-all, none in the Unread view), seen rows (nothing before the landing or without a
  scroll, a commit on leaving, a stale `didLand` ignored), landing (only when owed, the
  deep link and its fallbacks) and the order (reversal, landings, persistence, the limit).
- `LastReadTests` (UI) has three tests. The acceptance test opens Reading, switches to
  All, and checks that the divider and `fx5m9` (the oldest new message) are on screen.
  The scroll test swipes up to the newest message, leaves, comes back and finds no
  divider, which proves the visibility and scroll-phase callbacks fire inside a `List`.
  The deep-link test checks that the detail opens, that the list behind it is on the
  message after Back, and that the divider is still drawn. All three pass on iPhone,
  iPad and, since #16, the Mac.
- `UITest.waitForHittable` waits for "on screen", because the landing scroll runs a
  moment after the rows appear.
- **Hittable isn't seen (#44).** The scroll test failed on iPhone in about 2 runs in 3.
  It swiped until `fx5m0` was hittable, and one swipe often stopped with the row only
  partly on screen. Hittable means any part of it is showing, and seen means 60%, so the
  commit listed `fx5m1`…`fx5m6`, the marker stopped one row short, and `fx5m0` stayed new
  with the divider under it. The runs that passed were the ones whose first swipe left
  `fx5m0` unhittable, so a second swipe brought it fully on screen. The test now swipes
  at least once and then until the list's title row (`messages.title`) is hittable,
  which puts the list at its top. The app's rule was right. The issue's first guess, a
  swipe inside the 300 ms before `didLand`, was wrong. Logging showed XCUITest starts the
  swipe about 5 s after `didLand`, and every swipe counted as the reader's.

## For later issues

- **#13:** call `environment.open(subscription:messageID:)` from the notification
  response with the subscription's store id and the ntfy id. Store the message first
  (the NSE has already done that for a push). A missing topic is ignored. The marker is
  frozen before the open moves it.
- **#9:** done: `MessagePreferences` and `SidebarPreferences` became `AppSettings`. The Reading section in Settings is where text options can go.
- **#11:** a prune can delete the marker message. That's fine, because the marker keeps its
  time. Unread messages are never pruned, so "new" messages survive.
- **#16:** done (see above). The skip in `testScrollingToTheNewestMovesTheMarker` is
  gone.
- **#17:** VoiceOver reads the divider as "New since you last read, above/below". Check
  how rotor navigation feels.
