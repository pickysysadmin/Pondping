# A server-chosen `time`: cap ties and the outboxes (#72)

Written 2026-12-18, from the second security audit's findings F-6cd1d9c628 and
F-95a04306b9. Both were checked against the code before fixing and held.

**Changed by #116** (`74-future-times.md`): a time from the future is now limited as it's stored, so
both "why not clamp" points below no longer hold. The fixes here stay.

A server (P5) picks every message's `time`. Two places trusted it to be spread out and
in the past.

## The cap's ties (F-6cd1d9c628)

`SwiftDataStore.trimRows` (#52) trimmed with batch deletes by time: the cutoff was the
time of the row at offset `excess`, and the delete took `time < cutoff`. When every
message has the same `time`, the cutoff equals it and nothing matches, so the cap
bounded nothing and every new batch ran a trim pass that removed nothing (G3).

**The fix keeps the batch delete and adds a second step.** After each pass's delete by
time, whatever is still over the limit goes by row: the oldest `excess` rows of that
pass (read ones, then any) sorted by `(time, ntfyID)`, fetching only `ntfyID`, then a
batch delete of those ids through the same `deleteMessages` that writes tombstones and
collects attachment paths. `ntfyID` is unique per subscription, so the order is total
and the topic ends at the limit exactly. Before, a topic could sit "a few over, never
under"; now it's never over.

- **Why not delete everything by row.** A store far over the cap (one from before #52,
  or a flood the extension stored) would load thousands of ids, and the extension has
  little memory. The batch delete by time still does the bulk without loading rows.
  The leftover is at most the rows sharing the boundary's second, and in sync and the
  extension, which trim after every write, at most the batch just stored. (Corrected in #105: a
  poll's batch had no limit, so sync now trims for every 500 new messages. `66-bounded-work.md`.)
- **Why not clamp a stored `time`** to the subscription's newest time, the audit's
  other suggestion. The time is shown to the reader and decides the order of the list
  and the last-read marker, and moving it would also change which tombstones expire
  (N7). The tie-break needs no change to what's stored.
- Which tied rows go is decided by the server's ids, which it also picks. That only
  chooses among its own topic's messages (N7).

## The outboxes (F-95a04306b9)

`OutboxSender.drain` sends read clears (#28) and deletes (#42) for every server from one
queue, newest `messageTime` first. On a retryable failure (429, 5xx, 408, no network)
it ended the whole drain and scheduled a retry. So one failing server stopped read state
and deletes reaching every other server, and a server that gave its messages a
far-future `time` kept its rows at the front of every retry.

**Now a retryable failure defers only that server, for the rest of the drain.** Its
remaining rows are skipped (not finished), and the next batch fetch leaves its
subscriptions out (`pendingClears(limit:excluding:)`,
`pendingDeletes(deletedBefore:limit:excluding:)`). Leaving them out of the fetch is the
part that matters: with more than a batch of future-dated rows, every fetch would
otherwise return only the deferred server's rows and the drain would never reach the
others. The retry is scheduled once the drain ends, and the backoff resets only after a
drain with no deferred server.

- A deferred server still gets **one request per drain**, the same as before, so a rate
  limit isn't hammered.
- As a guard against spinning, a batch that finished nothing and deferred no new server
  ends the drain. With the exclusion it shouldn't happen.
- One timer and one backoff are shared by both servers' retries. A per-server backoff
  would be more precise, but other servers don't need the timer: any new read or
  delete triggers a drain anyway.

**`messageTime` isn't clamped**, though the issue suggested it. A clamped future time
is `now`, which still sorts ahead of every real (past) time, so the order wouldn't
change. With the per-server deferral, the order across servers no longer decides
whether a server's rows go, only which go first. A tombstone's `messageTime` also
decides when it expires, which is a separate trade-off (N7).

## Tests

- `MessageCapTests`: `F_6cd1d9c628_ties` (replaces the old "a few over" test, now exactly
  the limit), `F_6cd1d9c628_sameTime` (20 messages with one time, read ones go first),
  and `MessageCapSyncTests.F_6cd1d9c628_syncSameTime` (a poll of same-time messages
  through `SyncEngine`). Tagged G3. With the identity delete disabled, exactly these
  three fail.
- `ReadSyncTests.F_95a04306b9_otherServersStillSync` and
  `DeleteMessageTests.F_95a04306b9_otherServersStillDelete`: a second server with more
  than a batch of year-3000 messages answers 503 or 429, and the first server's row is
  still sent, one request goes to the failing server, its rows stay queued, and a retry
  is scheduled. Both fail with the old "end the drain" behaviour. Tagged I6a, the
  invariant Eric added for this (one server's retryable refusal defers only its own rows).
