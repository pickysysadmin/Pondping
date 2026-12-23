# When a tombstone is written and when it goes (#84)

Written 2026-12-20, from the third security audit's findings F-c141321c79,
F-e54ed3667a, X-614c0b6824 and X-c4b55f3bb4, plus a code review's note on the
tombstone fetch. Each was checked against the code before fixing. Three held as
written. F-e54ed3667a didn't hold on OS 27 (see below), but its fix went in anyway.

**Changed by #99** (`60-sequence-order.md`): the line is now 60 s behind the marker, not the
marker itself, for scheduled messages that arrive late. Tombstones cover that minute, and a
server's `message_delete` leaves one there too.

**Changed by #116** (`74-future-times.md`): the marker's time is limited to the device's clock plus 30 s,
so the check is never off. "Not while the marker is in the future" below is gone.

**Changed by #119** (`76-alert-record.md`): a trim, and a tombstone dropped past the ceiling, first tell the
alert record, because the message can come back unread.

## The rule: behind the marker and not stored means removed

The tombstones from #42 expire once the `since=` marker passes them, because "a `since=` poll
can't return them". Three other paths can, though:

- **The stream's own resume cursor** (`NtfySubscription.Pump.marker`), the id of the
  last message it handed on. A pull-to-refresh while the stream is down moves the stored
  marker past it, and the reconnect replays everything after the older id
  (X-614c0b6824).
- **The extension's fetch by id**, for a late push or one the relay replays
  (X-c4b55f3bb4). It never looks at the marker.
- **A poll that falls back to the whole cache**: ntfy answers a well-formed id it doesn't know
  with everything it has, and a refused marker falls back to `since=all` (#58).

The same paths brought back rows that never had a tombstone: retention and Delete All Read
of rows behind the marker, and a server's `message_delete`.

**Chosen: `upsert` skips a message that isn't stored, has no stored row in its sequence, and
is strictly older than the marker as it stood when the call began.** Every message up to the
marker was stored when the marker moved, so a message behind it with no row was removed on
purpose: deleted, pruned, trimmed or deleted on the server. One rule covers every path and
every kind of removal, and it's what makes expiring tombstones by the marker correct.
Tombstones now only have to cover messages at or after the marker, and those are the only ones they cover.

- **Strictly before**, because ntfy's times are whole seconds and a message in the marker's
  second can still come after it. Tombstones cover that second.
- **The marker from before the call**, so a batch can't hold back its own messages.
- **An update** (a new id in a sequence that has a row) still goes through. It replaces
  the row, so nothing comes back.
- **Not while the marker is in the future** (by the store's clock, `SwiftDataStore.now`). A
  server whose clock ran ahead would otherwise silence its topic until real time caught
  up. That case falls back to tombstones alone, which N7 already accepts for a future
  `time`.
- **A message behind the marker that was never stored** would also be skipped. With ntfy that
  takes a server whose clock stepped back more than a second between two messages. A
  hostile server gains nothing, because it could leave the message out anyway.

Not chosen:
- **Expiring tombstones by age** (for example 24 h, past ntfy's default 12 h cache), which
  the audit suggested. It covers only the reader's deletes. Pruned and Delete All Read rows
  behind the marker would need a tombstone each, as many as 10,000 a topic, and a server
  delete would need one too.
- **The stream resuming from the stored marker.** That fixes the stream only, and it would
  need a store call inside the networking layer.

## The cap writes no tombstones (F-c141321c79)

`trimRows` passed `leavesTombstones: true` like retention. A server that repeats one `time`
keeps the marker still. So once a topic was full, each trimmed row (about one per new message) left a
tombstone that never expired. Moving the overflow into `DeletedMessage` got around the
10,000-message cap, and the first marker move then loaded all of them in one fetch.

Trims now leave none. The reader didn't delete those rows. A trimmed row behind the marker
is kept out by the rule above. One in the marker's own second that comes back is the
topic's oldest, and goes again at the next trim. It's unread, though, so if the topic has read rows,
one of those goes first. Only a server that repeats one `time` can cause that, and it stays
within its own topic.

**A ceiling as well: `tombstonesPerTopic`, the message cap (10,000).** Retention and Delete
All Read still leave a tombstone for each row at or after the marker, and a stuck marker
lets those pile up too. Each prune of a server that always sends one old `time` added a batch.
`writeTombstones` drops the oldest (by message time, then sequence) past the ceiling.
Tombstones that still have a server delete to send are never dropped or counted. They're
the reader's own deletes, one tap each, and stay until sent. A reader's ordinary deletes
never come near the ceiling.

`dropPassedTombstones` stays a single fetch, now of one column. It's bounded by the ceiling
plus queued deletes. Only the app's sync moves the marker, so it never runs in the extension.

## The tie pass in batches (F-e54ed3667a)

The finding was conditional on SQLite refusing a wide `IN` list. **It didn't on OS 27:**
`F_e54ed3667a_wideTie` trimmed 32,990 ids sharing one second in one predicate on the iPhone
simulator, before the change, and passed. The tie pass now deletes in batches of
`fetchBatchSize` (500) anyway, like every other id list in the store, because nothing
promises the next SQLite will do the same, and a throw there stops retention for every topic
(`RetentionPruner`'s `try?`). The test stays as the guard.

## Lighter tombstone reads (code review)

`deleteMessages(subscriptionID:…)` fetched whole rows, with bodies and attachment
fields, only to build `DeletedMessages.Record`, which is meant for an undo. It now fetches the four
columns a tombstone uses (`subscriptionID`, `sequenceID`, `ntfyID`, `time`) into a
`TombstoneKey` (since #117 in pages, saved before the delete: `75-paged-fetches.md`). With trims no longer writing
tombstones, the flood case that worried the review (a whole trimmed batch at the marker's
time, in the extension) no longer reaches this fetch at all.

## Tests

`TombstoneLifecycleTests`, each named after its finding:

- `F_c141321c79_capLeavesNone`: three rounds of same-time messages trimmed, and no tombstones.
  `F_c141321c79_ceiling`: Delete All Read under a stuck marker keeps 4 of a ceiling of 4,
  plus the queued server delete, and the oldest go first. Both tagged G3.
- `F_e54ed3667a_wideTie`: 33,000 messages in one second trimmed to 10. Tagged G3.
- `X_614c0b6824_streamReplay`: a deleted message replayed after its tombstone expired.
  `X_614c0b6824_wholeCache`: a poll answered with the whole cache, through `SyncEngine`.
- `X_c4b55f3bb4_fetchByID`: a late push for a message deleted by hand, cleared by Delete
  All Read, and deleted on the server. `X_c4b55f3bb4_newPushesStay`: a push in the marker's
  second or after is stored. `X_c4b55f3bb4_futureMarker`: a marker in the future holds
  nothing back.

`DeleteMessageTests.tombstonesExpire` now expects the expired message to stay out.

With the rule off, trims leaving tombstones and the ceiling off, exactly the six new tests
that guard a rule and `tombstonesExpire` failed. The two that check what still gets in
passed either way.

**Every test store has a fixed clock** (`TestDate.storeNow`, 2030), passed as `now:`. Before
this, the guard would have been off for fixtures at `TestDate.reference` (January 2027) until
that date, and turned on after it.

## Threat model

Eric approved these on 2026-12-20, after the fix:

- **I6c** (S1): a message that isn't stored, has no row in its sequence and is strictly older
  than the marker isn't stored again, on any path, unless the marker is in the future. It's
  tagged on `X_614c0b6824_streamReplay`, `X_614c0b6824_wholeCache` and
  `X_c4b55f3bb4_fetchByID`, which fail with the check off.
- **G3** gains the tombstone bounds: the cap's trims leave none, and a topic keeps at most
  10,000 without a queued server delete (`tombstonesPerTopic`, `dropTombstonesOverLimit`).
- **N7** says a future `time` also turns off I6c's check until real time catches up.
