# The sync marker never passes a gap (#100)

Written 2026-12-22, from the fourth security audit. Both findings held against the code.

## The rule

**Everything before a topic's `since=` marker has been fetched**, except what ntfy itself leaves
out (see the end of this note). `upsert` relies on it: a
message that isn't stored and is well behind the marker counts as removed (I6c), so one the
marker skipped is lost for good.

## A gap before live messages (F-92e9f27c9e)

The stream's catch-up ran once and its result was ignored. If it failed, or was cut at 16 MiB
or 60 s, the next live message moved the marker past what was missed.

- **`NtfyClient.poll` returns an `NtfyPollEnd`**, which says whether the answer was cut (the messages
  come in batches before it, #114).
- **A cut poll is carried on** from its last event, up to `maxPollsPerCatchUp` (4) times. Each
  answer is stored before the next is asked for, so only one is in memory. It stops early if the
  answer gets no further.
- **`SyncEngine.topicsBehind`** holds the topics that haven't caught up since their stream
  connected, or connected again after a drop (#112). Their live messages are stored and shown, but don't move the marker.
- **What closes a gap:** a complete poll that started after the gap opened. A pull-to-refresh, a
  background refresh and a reconnect all retry. Since #123, so does a timer
  while the stream is up, for a poll that failed (`79-outbox-gate.md`). A refused topic (403 or 400)
  waits for a refresh, not a reconnect.
- **A live message the store fails to write** opens a gap too. Before, the next one moved the
  marker past it.

While a topic is behind, Recent Activity sorts it by the marker's time, not its newest live
message. A backlog longer than four polls isn't shown as an error, because it gets shorter with
each catch-up.

## Deletes and clears (X-d372aefb08)

Only messages moved the marker, so a cut poll of nothing but deletes and clears was fetched again
every time. `MessageStore.resumeSync(after:subscriptionID:)` now stores the last event's id after
a cut poll.

- **Only after a cut poll.** `19-read-sync.md` had decided against moving the marker past clears
  and deletes. Eric approved this exception on 2026-12-22. A complete poll still leaves the
  marker on the last message.
- **The id moves and the marker's time doesn't.** The time says how far messages got, and the
  floor, the tombstones and Recent Activity read it.

## What ntfy does with these ids

Checked on 2.38.3 in Docker:

- `since=<id of a clear or delete>` returns only what came after it, as for a message.
- Within the id's own second it can also return earlier events. `upsert` skips those.
- A scheduled message comes back unless its time is before the marker's (`60-sequence-order.md`,
  corrected the same day).

## ntfy's own cap drops the oldest messages (#109)

Found after #100 was closed. Since 2.28, ntfy caps one replay at 10 MB a topic, keeps the
**newest** messages, and sets `X-Messages-Truncated: 1` on a poll. Checked on 2.38.3 with default
settings: an alert followed by 2,900 messages of 4 KB was missing from both `since=<marker>` and
`since=all`.

**The messages can't be recovered, so the reader is told.** `since=` has no upper end, so every poll
returns the same newest 10 MB. Only a push, which fetches by id, brings them. So the marker isn't
held back either: the topic would fetch the same 10 MB each time, against the visitor's daily bandwidth.

- **`NtfyPollBatch.droppedOldest`** is the header, apart from `isTruncated`, which can be carried on from.
- **The notice** is a row at the top of the topic's list, with Dismiss. The list can open further
  down, so the topic's sidebar row has the warning triangle and says "older messages missed".
- **It's saved** (`MissedMessages`), because the server says it once and may say it to a background
  refresh. In the settings store like `ServerTime`'s marks, so there's no new schema version. It's
  noted before the messages are stored, since storing them moves the marker.
- **A new subscription to a busy topic gets no notice.** What was left out is older than the oldest
  message kept, so if that one is from before the subscription, nothing was missed. Having no marker
  isn't the test: a quiet topic that never had a message is where a flood would hide the first alert.
  This compares the server's clock with the device's, so a clock that's off can be wrong either
  way for a flood within that difference of subscribing.

**The carry-on above still covers** a poll cut at 60 s, and servers older than 2.28 or with a cap
above our 16 MiB. A current server at its defaults normally stops short of our 16 MiB limit.

### The live stream doesn't say it (#112)

A stream that reconnects with `since=<id>` gets the same capped replay **without the header**, checked
on 2.38.3 the same day (single and multi-topic). So a flood during a dropped connection, such as a
Mac asleep, hid an alert and showed no notice.

- **Every reconnect after a drop now polls each topic** from its marker, as the first connection does.
  Until that poll is done, replayed and live messages don't move the marker. This reverses a decision
  in `05-sync.md`; Eric approved it on 2026-12-22.
- **The cost** is one poll a topic for each drop, usually with a near-empty answer. There's no exception
  for a short drop: a dead connection can go unnoticed for a while, so its real length isn't known.
- **Not covered:** the immediate reconnect after the stream's buffer overflows (#70, `38-floods.md`).
  A busy stream does that over and over, and a poll each time would add to the load. If more than 10 MB
  arrives on a topic while sync is that far behind, the oldest is still missed without a word.

## Tests

`SyncMarkerTests`, named after the findings. The threat model gained **I6e**.
`MissedMessagesTests` (unit and UI) covers #109 and #112.
