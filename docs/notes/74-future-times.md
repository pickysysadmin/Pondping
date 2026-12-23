# A message's time is never far in the future (#116)

Written 2026-12-23. A server picks each message's `time`. #72, #83, #84 and #99 each guarded one more
place that a time from the future got into. Eric approved limiting it instead on 2026-12-22, which
replaces "why not clamp" in notes 40 and 50, and N7's exception.

## The rule

**`Message.time` is limited once, in `SwiftDataStore.upsert`, to this device's clock plus 30 s**
(`futureAllowance`). The list, the cap, retention, read cutoffs, the marker and the queues use it as it
is. Every path that stores a message goes through `upsert`: polls, the stream and the extension.

`originalTime` keeps the server's own time when it was limited, and is nil otherwise. **Whether one event
is newer than another, and whether a message is behind the marker, goes by `orderTime`** (the server's
own time), never by `time`. A limited time depends on when the message arrived: an old version delivered
again would get a later one than its update has, and replace it.

| Question | Goes by |
|---|---|
| Place in the list, cap, retention, cutoffs, last read, queues, the marker's time | `time` |
| Is this older than the stored row (I6d), its delete or its clear | `orderTime` |
| Does a tombstone hold it back, is a tombstone needed, may it go (I6c) | `orderTime` |

**Delete and clear events aren't limited.** Their times are compared with a message's `orderTime` and
never stored, so both sides are the server's own. Limiting one side would make a delete older than the
message it's for.

## Why 30 s

- Clocks set over the network agree to well within a second, so an honest server's times are kept.
- **It must stay under `lateArrivalAllowance` (60 s).** The marker takes the limited time. When a server
  whose clock ran ahead is put right, its next messages are up to 30 s behind the marker, and anything
  more than 60 s behind it counts as removed. The 30 s left covers ntfy's timer for scheduled messages.
  A test pins this.

## Delivered again

The time changes only when the server's own time does. So a repeat leaves the message, its place and the
marker alone. A deleted message from the future keeps its tombstone after the marker passes, because
nothing else would keep it out. Such tombstones count toward the ceiling of 10,000 (G3).

A message from the future that the cap trimmed can come back if the server sends it again, as one trimmed
near the marker already could. Trims write no tombstones (note 49).

## When the device's clock is wrong

- **Slow.** Every honest message is from the future. Each is put a millisecond after the last, or after
  the marker if that's later than the clock allows, so they keep the server's order and stay on top.
  They're stored and notify. Their times stay slightly off after the clock is put right.
- **Put back after running fast.** The marker can then be in the future. `tombstoneFloor` counts it as no
  later than the clock plus 30 s, so new messages still get in. It isn't an exception to I6c: the check
  is always on.

## Schema V4

`originalTime` is a new optional column on `Message` and `DeletedMessage`. Versions V1 to V3 listed the
live classes, so the column would have changed what they describe. `PondpingSchemaV3` now has frozen
copies of both. `FutureTimeTests.thirdSchemaIsFrozen` compares their hashes with ones recorded from a
store written before the change.

**The migration also limits the times already stored**, in their order. It runs once, on purpose. Doing it
in every prune would flatten the whole history on a device whose clock is reset to years ago. A failure
there doesn't stop the store from opening.

## Tests

`FutureTimeTests`. `TombstoneLifecycleTests.X_c4b55f3bb4_futureMarker` tested the exception that's gone:
it expected messages years behind the clock to be stored. It now sends them at the time the server's
clock is put right. `MarkAllReadBoundsTests` expects the limited time as the cutoff.
