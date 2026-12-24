# One paging helper, and a check that every fetch is bounded (#117)

Written 2026-12-23. #52, #70, #71, #82, #83, #84 and #105 each bounded one more fetch by hand, so a
new one started out unbounded and nothing said so.

## The helper

`ModelContext.forEachPage` (`PagedFetch.swift`) hands over the rows matching a predicate, 1,000 at a
time, and saves after each page.

- **Pages follow `persistentModelID`.** Each starts after the last row of the one before, so rows can
  change or be deleted, by this process or the extension, and no page skips or repeats one. With an
  offset they shift.
- **`(time, ntfyID)` isn't a unique order.** The server picks both, so two topics can share them. The
  model id is unique, and SwiftData sorts and compares by it (checked on macOS 27.3).
- **A cancel throws between pages**, with nothing unsaved. `finishesIfCancelled` is for work that's worse
  half done: Mark All as Read, a bulk delete, dropping queued server deletes, the one-time V4 step.
- **It saves pending changes first.** SwiftData merges those into a page in memory, where its order and
  limit aren't the store's.

## What it was worth

macOS 27.3, on disk, five topics of 10,000 messages, 2 KB bodies. Memory is the rise in footprint.

| Work | Before | After |
|---|---|---|
| `attachmentLocalPaths`, 50,000 | 0.65 s, 171 MB | 0.66 s, 10 MB |
| `clearAttachmentLocalPaths`, all 50,000 | 63 s, 473 MB | 9.5 s, 8 MB |
| `removeAllPendingDeletes`, 50,000 | 47 s, 203 MB | 5.6 s, under 1 MB |
| Delete All Read, 40,000 owing tombstones | 46 s, 43 MB | 13 s, 15 MB |

**The slow part was the save, not the fetch.** Its time grows faster than its rows. The store is one
actor, so everything else waited. The second row needs no attacker: a backup leaves attachment files out,
so after a restore every path is cleared at launch.

## What moved, and what didn't

- **Moved:** the four above, Mark All as Read, a prune's aged-out attachments, the file paths a bulk
  delete collects, and the tombstones and clears in V4's `limitStoredTimes`.
- **Tombstones are now written before the bulk delete, not after** (#42 wrote them last). They're saved a
  page at a time, so if the app stops, no message is gone without its tombstone. One for a message that's
  still stored holds nothing back.
- **Mark All as Read saves at least once a topic.** Small topics used to share a save (#83). One topic of
  5,000 and 49 of 5 take 1.3 s, and `mark 7,500 read` stayed under its baseline (1.9 s against 2.5 s).
- **By hand, with a limit:** search and the download queue need the newest first, and V4's messages need
  their order. The first two now break ties by the model id. Search has used no offset since #124
  (`80-shared-sequences.md`).
- **Whole:** `dropPassedTombstones` runs inside `upsert`, before its save, so pages would store half a
  batch. It holds at most 10,000 (a `fetchLimit` since #124: there could briefly be more), and no longer
  reads tombstones from the future each time the marker moves (left over from #116).
- **`restore` was already bounded**: it fetches by id, 500 at a time.
- **`MessageQuery.limit` can't be nil** and defaults to 10,000. The app always gave one; only tests didn't.

`fetchCount` and `delete(model:where:)` don't load rows, so the check leaves them alone. Deleting 50,000
rows took 0.56 s and 86 MB, in the app only.

## The check

`scripts/check-fetch-rules.sh`, run by `run-tests.sh unit`, fails on a `FetchDescriptor` with no
`fetchLimit`, helper or `// fetch-rule: <why it's bounded>`. `@Query`, `fetchIdentifiers` and `enumerate`
need a reason too. A grep can't see whether a limit is sensible, or is set only on some paths, as
`messages(matching:)` did. Give it a folder to try it on other files.

It was checked on a file with five bad fetches and three good ones, and named exactly the five.

## Tests

`PagedFetchTests`. With pages by offset and no cancellation check, seven of them and both paging tests in
`MarkAllReadBoundsTests` failed. The equal-times test and the search and queue test passed even so: SQLite
happened to return ties in a steady order. They check the result, not the key.
`FutureTimeTests` failed when the tombstone query compared `messageTime` alone.

The threat model gained **G6**.
