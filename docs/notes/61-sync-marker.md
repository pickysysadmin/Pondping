# The sync marker never passes a gap (#100)

Written 2026-12-22, from the fourth security audit. Both findings held against the code.

## The rule

**Everything before a topic's `since=` marker has been fetched**, except what ntfy itself leaves
out (see "Not fixed" below). `upsert` relies on it: a
message that isn't stored and is well behind the marker counts as removed (I6c), so one the
marker skipped is lost for good.

## A gap before live messages (F-92e9f27c9e)

The stream's catch-up ran once and its result was ignored. If it failed, or was cut at 16 MiB
or 60 s, the next live message moved the marker past what was missed.

- **`NtfyClient.poll` returns an `NtfyPoll`**, which says whether the answer was cut.
- **A cut poll is carried on** from its last event, up to `maxPollsPerCatchUp` (4) times. Each
  answer is stored before the next is asked for, so only one is in memory. It stops early if the
  answer gets no further.
- **`SyncEngine.topicsBehind`** holds the topics that haven't caught up since their stream
  connected. Their live messages are stored and shown, but don't move the marker.
- **What closes a gap:** a complete poll that started after the gap opened. A pull-to-refresh, a
  background refresh and a reconnect all retry. There's no timer. A refused topic (403 or 400)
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

## Not fixed: ntfy's own cap drops the oldest messages

Found after #100 was closed. Since 2.28, ntfy caps one replay at 10 MB a topic, keeps the
**newest** messages, and sets `X-Messages-Truncated: 1`. Checked on 2.38.3 with default settings:
an alert followed by 2,900 messages of 4 KB was missing from both `since=<marker>` and
`since=all`.

- **Pondping doesn't read that header.** It takes the answer as complete, and the marker passes
  the dropped messages without a word.
- **Asking again can't get them.** `since=` has no upper end, so every poll returns the same newest
  10 MB. Only a push, which fetches by id, brings them.
- **The carry-on above still covers** a poll cut at 60 s, and servers older than 2.28 or with a cap
  above our 16 MiB. A current server at its defaults normally stops short of our
  16 MiB limit.

## Tests

`SyncMarkerTests`, named after the findings. The threat model gained **I6e**.
