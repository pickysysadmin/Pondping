# Rows that share a sequence, and two other unbounded reads (#124)

Written 2026-12-23, from the fifth security audit. All three findings held against the code.
#117 made every fetch bounded or explained, and two of the explanations weren't true.

## A message keeps its sequence (F-4cf7161758)

`Message.apply` overwrote `sequenceID` when a message was delivered again, so a server could send
10,000 stored ids once more under one sequence, and every later event for it loaded 10,000 whole
rows. Measured on macOS 27.3 with 32 KB bodies, on disk: one update to such a sequence raised the
footprint by 376 MB with the old fetch, and by 7 to 8 MB with the new one, in about a quarter
second either way. The extension has about 24 MB to spare. Not measured on an iPhone.

**`apply` no longer sets `sequenceID`.** It's set once, when the row is made. Only that field is
ignored; the rest of the second copy is stored, as before. Refusing the whole copy would also have
refused nothing real, but the sequence is the only field that moves a row.

Checked against ntfy 2.38.3 in Docker, so that nothing real is refused: every publish gets a new id,
updates included. A clear and a delete carry the sequence with ids of their own. An update to a
scheduled message not yet delivered replaces it, again with a new id. A publisher can't choose an id.
No poll returned one id with two sequences.

## Rows that already share one are kept

The issue suggested keeping only the newest when they're next touched. **Nothing extra is removed.**
In a store a hostile server merged, they're different messages that may be unread, and the reader
would lose all but one. They're bounded by the cap, so what mattered was what an event holds at once:

| Event | What it does with them | Holds |
|---|---|---|
| A message in the sequence (app or extension) | `fetchNewestRows`: the newest decides, and an update rewrites it | A page of 200 light rows, and one row a sequence |
| `message_clear` | Marks each unread one at or before its time | A page, saved page by page |
| `message_delete` | Removes each one at or before its time, as before | A page, with its tombstones and file paths |
| Undo | Puts a row back beside them | A page |

All go through `forEachRow`, which is `forEachPage` over 500 sequences at a time.

- **The time still grows with the rows**, up to the cap: `sequenceID` has no index, so any lookup by
  it reads the topic. A fetch per sequence with a limit of one would have scanned the topic once for
  each of 500 sequences (#99, F-ef17750bfb).
- **Pages of 200**, not 1,000: the same update took 12 MB with pages of 1,000.
- **A server's delete is no longer one save.** If the app stops between pages, the marker hasn't
  passed the delete, so it comes again.
- **Undo** skips a row whose sequence has one again, because an update arrived in between
  (`25-delete-messages.md`). A row deleted from a sequence that already held others is now put back
  anyway (`DeletedMessages.Record.sharedSequence`). Without that, undo would have lost it.
- **Deleting one doesn't go to the server**, even with Sync Deletes with Server on: a `DELETE` names
  the sequence, and the server's `message_delete` would then remove the others. The last one left is
  sent as usual.
- **Left as it was:** reading one of them queues a clear for the sequence, which marks the others read.
- Only a store from before this, or the app and the extension storing into one sequence at the same
  moment, can hold such rows.

## Read states (X-013681d439)

`readStates`, asked about every delivered notification, fetches two columns and keeps only the answers
of each batch of 500. How many notifications the system keeps is still unmeasured.

## Search (F-4565774dd9)

`messages(matching:)` checks for cancellation before each chunk of 1,000, and yields between chunks.

- **So the store changes under a search**, and offsets no longer work. A chunk starts after the last
  row of the one before, by `(time, model id)`. A test with the offsets put back repeated and skipped
  rows.
- **A row can be missed or stale**: one whose time an update moved forward, or one deleted after it
  matched. Both changes reload the list, which searches again.
- **A cancelled search changes nothing in the list**, not even the failure message.
- **Only a search the reader types past is cancelled.** One started by a reload runs to the end and is
  dropped if a newer load has started. Cancelling those too could leave a flooded topic's search never
  finishing.

## The fetch-rule reasons

- The one that said "normally one row each" is gone with its fetch.
- The ones that said "one row for each of at most `fetchBatchSize` ids" bounded a batch, and not what
  was kept. They now name the unique key and what callers pass.
- `dropPassedTombstones` has a `fetchLimit`. "At most `tombstonesPerTopic`" wasn't always true: queued
  server deletes join once sent, and a trim waits while the alert record can't be written.
- The others (servers and topics the reader added) hold.

`check-fetch-rules.sh` now fails on a reason that says "normally" or "usually", on its line or the
comment lines after it. Checked by hand on a file with three such reasons, which it named.

## Tests

`SharedSequenceTests`, named after the findings. They count rows a page or a batch held and chunks a
search ran. With each fix undone, its test failed. The threat model's I6d and G6 changed.
