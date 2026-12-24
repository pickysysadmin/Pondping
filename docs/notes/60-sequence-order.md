# Late and replayed events don't override newer ones (#99)

Written 2026-12-22, from the fourth security audit. All the findings held against the code.

## The rule

**An event applies to a sequence only if it isn't older than the message the stored row
holds.** The order is the server's `time`. It holds for a push, a poll and the stream resuming.
`upsert` decides it in one place, `SwiftDataStore.isSuperseded`; deletes and clears compare
their own time with the row's.

| Event | Older than the row | Finding |
|---|---|---|
| An update, or the sequence's original | Skipped. Still moves the marker | F-7f8685f44c, X-e0161a2d87 |
| `message_delete` | The row stays | X-53ef595877 |
| `message_clear` | The row stays unread | X-070a4f1124 |

**Ties.** ntfy's times are whole seconds, so progress updates often share one. The last to
arrive wins, because that's the server's order. A replay inside that second can still roll a
row back. Refusing ties would lose real updates. The one exception is the original (its id
is the sequence id), which came first, so it loses a tie.

A late push for a superseded message shows the extension's generic text, as one for a deleted
message does (`25-delete-messages.md`). A replayed push is silent since #106 (`67-replayed-pushes.md`).

A store from before this may hold a sequence with two rows. Updates go to the newest.

## A minute behind the marker (F-46ee4dd2d3)

`49-tombstone-lifecycle.md` kept out anything not stored and strictly older than the marker.
That lost scheduled messages. Checked against ntfy 2.38.3:

- A scheduled message carries the time it was due and goes out on a timer. One arrived 3 s
  after its time, behind three newer messages.
- **A `since=<id>` poll doesn't return it if its time is before the marker's**, so once a newer
  message has moved the marker, the stream or a push is the only chance to store it. When it was
  scheduled makes no difference.

(Corrected 2026-12-22. This said a marker published after it was *scheduled* never returns it.
On 2.38.3, over five topics, all 76 markers at or before the message's time returned it, the
same second included, and none of the 70 later ones did. ntfy's query agrees: `time >= marker's
time`, or stored after the marker. A scheduled message is stored when it's scheduled.)

So the line is now `lateArrivalAllowance` (60 s) behind the marker. `tombstoneFloor` is that
line, and writing and expiring tombstones use it too, so what was removed in that minute stays
out. A message the cap trimmed there has no tombstone and can come back until the next trim.

A scheduled message delivered while nothing is listening, with the marker already past its time, is
still missed unless a push brings it. That's how ntfy's `since=` works.

## Server deletes leave a tombstone (X-35be865cb4)

The server still answers a poll by id with a message it has deleted (checked on 2.38.3). A
`message_delete` now leaves a tombstone for a row at or past the floor.

Not for a row in the delete's own second. The tombstone would also hold back a message
republished in that second, and losing one is worse than an old one returning.

## New content cancels a queued server delete (X-472e587e9f)

A `DELETE` names the whole sequence, so one still queued would also delete an update the reader
never saw, for everyone. Storing new content in the sequence now cancels it. A read clear queued for the
old content goes too, even if its row was deleted since (found while fixing this).

The update has to be fetched first, so **a queued delete or read clear waits until its topic has been caught up**
(`79-outbox-gate.md`). #99 only made deletes wait, and only after coming to the front; #123 found the moments that
missed. A server that can't be reached keeps them waiting, but it couldn't take a `DELETE` either. One that refuses
reads (401, 403) lets them go, because it might still take a delete. An update published between the catch-up and
the `DELETE` can still be lost.

## Bounded upserts (F-ef17750bfb)

`upsert` ran one unindexed fetch for each update. It now fetches the batch's sequences once.
8,000 updates over 8,000 rows went from over a minute to about 5 s, with the test's setup.

`SyncEngine.apply` stores 500 messages at a time and checks for cancellation in between. This
replaces "written whole or not at all" in `53-background-time.md`. The reason for that rule
still holds: `apply` stops only between events, in order, so the marker never passes a delete or
clear that wasn't applied.

## Attachments (F-f365bfed38)

`Message.apply` clears the attachment when the message has none it can store. Before, an update
showed the replaced message's file as its own. The launch sweep removes the file.

## Tests

`SequenceOrderTests`, named after the findings. Each finding's test was run with its fix undone,
and failed. The threat model gained **I6d** (the rule) and a reworded **I6c** (the allowance).
