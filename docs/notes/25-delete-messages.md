# Deleting a single message (#42)

Decided on 2026-12-14. Before this, a reader could only remove messages in bulk: retention
(#11), Delete All Read, or unsubscribing. The official ntfy app has swipe-to-delete, so
readers coming from it look for one.

## What's there

| File | Contents |
|------|----------|
| `Persistence/Models.swift` | `DeletedMessage` (tombstone and server-delete outbox), `PondpingSchemaV3`, and the V2 → V3 stage (lightweight) |
| `Persistence/SwiftDataStore.swift` | `deleteMessages(_:sendsToServer:)`, `restore(_:)`, `pendingDeletes`, `finishPendingDeletes`, `removeAllPendingDeletes`; `upsert` skipping tombstoned messages and dropping passed tombstones; retention's and Delete All Read's tombstones |
| `Persistence/Snapshots.swift` | `DeletedMessages` (whole rows, for an undo) and `OutboxItem`, which `PendingClearSnapshot` and `PendingDeleteSnapshot` both name |
| `Networking/NtfyClient.swift` | `delete(topic:sequenceID:)`, which is `DELETE <base>/<topic>/<seq>`. It's also on `NtfyAPI` |
| `Sync/OutboxSender.swift` | The old `ReadSyncSender`, made generic over its outbox: `OutboxSender.readSync` (#28) and `OutboxSender.deleteSync` |
| `Features/Messages/MessageDeleter.swift` | The delete, its undo window and what waits for it |
| `Features/Messages/UndoBanner.swift` | "Message deleted · Undo" |
| `App/ShakeGesture.swift` | Shake to undo, on iOS |
| `Features/Messages/MessageListView.swift`, `MessageDetailView.swift`, `App/AppCommands.swift` | The swipe, the context menu, the accessibility action, the detail's toolbar button and ⌫, and Message ▸ Delete |
| `Features/Settings/AppSettings.swift`, `SettingsView.swift` | `syncsDeletes`, shown in the Reading section as "Sync Deletes with Server" |

## Decisions

**Local by default, the server by choice.** Eric's call: a delete stays on the device unless
the reader turns on **Sync Deletes with Server** (Settings ▸ Reading), which is off by default.
It's the same pattern as Sync Read Status (#28), but defaulting the other way. A clear only
marks something read, while a delete can't be taken back, and it removes the message for
everyone who reads the topic, not just this reader.

**Undo, not a confirmation.** Eric's call, with shake to undo on top. The delete happens at
once and the message can be put back for **10 seconds**: from the banner, by shaking the
device, or with Edit ▸ Undo (⌘Z) on the Mac. Only the last delete can be undone, as in Mail.
A second delete, or the app leaving the front, closes the first's window early.

**What waits for the window:** the attachment files (`RemovalResult`, removed by
`AttachmentDownloader.removeFiles`), and the server delete. A server delete can't be taken
back, so the outbox only sends deletes older than the window (`pendingDeletes(deletedBefore:)`,
going by `DeletedMessage.deletedAt`). Because it goes by the stored time and not by a timer,
a quit inside the window loses only the undo. The files go at the next launch's orphan sweep,
and the server delete goes with the next drain.

**Undo restores the row whole.** `DeletedMessages` carries every column, because a
`MessageSnapshot` drops some of them: an unread row's `readAt` (#34), the raw actions JSON,
and a nameless attachment. A record whose sequence has a row again by the time of the undo
(an update arrived in between) is skipped, so the sequence doesn't become two rows. Since #124 a record
whose sequence already held other rows when it was deleted goes back anyway, and such a delete isn't sent to
the server (`80-shared-sequences.md`).

**Keyboard on the Mac.** Message ▸ Delete has no key equivalent. ⌘⌫ would beat the search
field's own ⌘⌫ (the same reason Unsubscribe has none), and a plain ⌫ in the menu would beat
every text field's backspace. The open message takes a plain ⌫ itself, through `onKeyPress`
in `MessageDetailView`, only while it has focus. A held key deletes one message, not one per
repeat.

**Where it is:**
- A trailing swipe on iOS and iPadOS, red, with no full swipe. The Read swipe stays on the
  leading edge.
- **Delete** in the row's context menu, after Mark as Read and set apart by a divider.
- A **Delete** custom accessibility action.
- **Delete** in the detail's toolbar, which closes the page. The deleter's reload finds the
  message gone, and `load` pops it, as a `message_delete` from sync already did (#6).
- **Message ▸ Delete** on the Mac.

**Everything that points at the message** is covered by the panes' reload, which
`MessageDeleter` calls: the rows and counts in both panes, the menu bar extra (#21), and the
badge. The badge update also runs `DeliveredNotifications.removeRead`, which already drops a
rewritten notification whose message is missing (#26). The last-read marker needs nothing,
because it's kept as a time on the subscription and survives its message going (#8).

## The trap: a deleted message must not come back

The issue worried that deleting a topic's newest message would move the `since=` marker back.
**It doesn't:** the marker is `Subscription.newestMessageID` (#4), which only moves forward
and which no delete touches. The real hole is narrower. The extension's push fetch
deliberately never moves the marker (so a dropped push is still caught up), so a message that
arrived by push sits *after* the marker until the next catch-up. Deleted before that
catch-up, it would be fetched again. A topic that has only ever had pushes polls `since=all`,
which refills it with everything the server still caches.

**Chosen: tombstones (`DeletedMessage`).** The option of a stored cursor that ignores which
messages are kept already existed. It couldn't be moved by push without losing #4's guarantee.

- **One row per sequence**, holding the deleted row's server time. `upsert` skips any message
  in that sequence **at or before** that time. That covers a catch-up, the live stream, and
  the extension fetching the deleted message late, which then counts as nothing new to show.
- **An update published later comes through** as new content, the way `SyncEngine.apply`
  already lets a message republished after a server's `message_delete` stay.
- **They expire on their own.** When `upsert` moves the marker, it drops the subscription's
  tombstones from strictly before the marker's time. Strictly before, because ntfy times
  are whole seconds. A tombstone still waiting to send its server delete stays until it's
  sent. A `since=` poll can no longer return those messages, but the stream's own cursor,
  the extension's fetch by id and a whole-cache poll can, so since #84 `upsert` also keeps
  out any message that isn't stored and is older than the marker
  (`49-tombstone-lifecycle.md`).
- **Retention and Delete All Read have the same hole**, and now leave a tombstone for each
  deleted message the marker hasn't passed, up to 10,000 a topic. The cap leaves none
  (#84). That's normally none: anything old enough to
  prune, or already read, was usually caught up long ago.
- **Unsubscribing** drops the topic's tombstones with its messages.
- **A sent server delete keeps its tombstone.** The server's cache still holds the original
  message, ahead of the delete event, and a poll from an older marker would replay both.

**No batch delete over unsaved changes.** `delete(model:where:)` only sees saved rows, and
the store's helpers rely on nothing being pending when one runs. So `upsert` drops passed
tombstones by fetching and deleting each one, since its own rows are still unsaved at that
point. The bulk deletes write and save their tombstones first, a page at a time (#117,
`75-paged-fetches.md`; until then they wrote them after the last batch delete).

Not chosen: holding deleted rows back with a hidden column. Every query, count and predicate
would have had to filter it, including the priority inboxes' tuned predicates (#41).

## The server delete

Checked in ntfy's `server/server.go` on `main`, as #28 did for `clear`:
- `DELETE /<topic>/<sequence_id>` (and `GET …/delete` from ntfy 2.25) goes through
  `limitRequestsWithTopic(authorizeTopicWrite(handleDelete))`, the same wrappers as `clear`.
  Read-only credentials get a 403, and a server older than 2.16 answers 404 or 405.
- `handleActionMessage` publishes a `message_delete` to subscribers, Firebase and web push.
  It's **not** dispatched upstream, so the relay never hears of it, and it's stored in the
  message cache, so an offline device gets it on its next poll.
- It also removes a *scheduled* message with that sequence, along with its attachment files.

The outbox reuses #28's sender, made generic (`OutboxSender`), with the same responses: a 2xx
is done; a 401 or 403 skips the topic for the launch, unless it's about the terms of service, which
keeps the queue (#145); a 404 or 405 skips the server for the
launch; 429, 5xx and network errors keep the queue and retry after 30 s, then 60 s, 2, 5 and
10 min. Switching the setting off empties the queue without sending. The tombstones stay.
Triggers: the undo window closing, coming to the foreground, the end of a topic's catch-up,
background refresh, and flipping the setting. None sends before the message's topic has been
caught up (#99, #123, `79-outbox-gate.md`). New content in the sequence cancels a queued
delete (#99, `60-sequence-order.md`).

**Schema V3.** `DeletedMessage` is a new entity, so the stage is lightweight.
`DeleteMessageTests.migratesFromV2` opens a V2 file to prove it. It's an entity rather than
columns on `PendingClear`, because every version lists the same live model classes, so a
column added to one would change V2's own version hash under it.

**The banner sits in the list's bottom inset**, stacked on the bar (`MessageListView`'s
`safeAreaInset`). As an overlay on the window, it covered the bar's filter and search field.
It takes no room when there's nothing to undo.

## Shake to undo

**The system's shake-to-undo didn't work.** UIKit offers it through the first responder's
`undoManager`. A SwiftUI list has no first responder, so a delete registered with SwiftUI's
`\.undoManager` drew nothing when the simulator was shaken. `ShakeGesture` catches the
window's `motionEnded` instead, and `UndoBanner` asks the system's own question, "Undo Delete
Message", with Cancel and Undo, only while the window is open. On iOS the delete isn't
registered with the undo manager at all (`MessageDeleter.menuUndoManager`), so the two can
never both ask. The Mac registers it, which gives Edit ▸ Undo (⌘Z).

Checked by hand on the iPhone simulator, by posting
`xcrun simctl spawn booted notifyutil -p com.apple.UIKit.SimulatorShake` in a loop during a
throwaway UI test: delete by swipe, shake, "Undo Delete Message", Undo, and the row was back.
XCUITest can't shake a device, so there's no committed test for it.

## Tests

- **`DeleteMessageTests`** (22): the store (rows handed back whole, a round-trip undo, an
  undo after an update, the queue, unsubscribing, the V2 → V3 migration); not coming back
  (a pushed newest message, a topic's only message polled `since=all`, a late duplicate push
  and a push for another message, a later update coming through, tombstones expiring, Delete
  All Read); the outbox (the window, keeping the tombstone, refusals, retry, switched off);
  and `MessageDeleter` (undo in the window, the undo manager's undo, the window closing, a
  second delete, leaving the app).
- **`NtfyClientTests`** covers the DELETE request and its refusals with the stubbed
  `URLProtocol`.
- **`AppSettingsTests`** covers the off default and the round trip.
- **`DeleteTests`** (UI): the trailing swipe and Undo on iPhone and iPad, the context menu on
  every platform (a right click on the Mac), and the detail's Delete.

## For later issues

- **A relay-only notification** (#26's `relayOnly`, when the extension didn't finish) for a
  deleted message stays until it's swiped away: `DeliveredNotifications` reads a missing
  message there as "not fetched yet". Asking the tombstones would fix it while they last.
- **A push for a message already deleted** shows the extension's generic text, because the
  store no longer has the row to rewrite it from. The extension can't withdraw a notification
  without the filtering entitlement. It only happens when a push arrives after the reader
  deleted the message from the stream's copy.
- **`LastReadTests.testScrollingToTheNewestMovesTheMarker` is flaky on iPhone, and was before
  #42.** It failed 2 runs in 3 on the base commit (`e3788ba`) on 2026-12-14. The marker
  only moves once the landing scroll has finished (`didLand`, 300 ms after the scroll), and
  the test's swipes can arrive before that, when they don't count as the reader scrolling.
- **Only single deletes go to the server.** Retention and Delete All Read stay local whatever
  the setting, because they're housekeeping on this device, not a decision about the message.
- **Undo after a sync delete.** If another device's `message_delete` for the same message
  arrives inside the undo window, an undo still puts the row back here, where it stays until
  retention. That needs two readers deleting the same message within 10 seconds of each other.
