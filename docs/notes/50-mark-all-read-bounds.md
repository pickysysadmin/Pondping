# Mark All as Read: pages and a cutoff for each topic (#83)

Written 2026-12-20, from the third security audit's findings X-af035b97cf and
X-91994487c7. Both were checked against the code before fixing, and both held.

## A cutoff for each topic (X-91994487c7)

Mark All as Read's cutoff was one date for the whole scope: the newest message in the
list when it last loaded (the bar, #4), or in the store at the tap (the sidebar, #62).
In All Topics or a priority inbox that newest message can be on any server, and a
server picks its messages' `time`. One compromised server's message dated 2100 made
the cutoff 2100, so every other server's messages that arrived after the list loaded
and before the reader confirmed were marked read unseen. Their notifications were
removed, their markers moved past them, and with Sync Read Status on, clears went to
those servers. One server's times decided read state on others, which N7 doesn't allow.

Now the cutoff is **one date per topic**, `ReadCutoffs`:

- **`readCutoffs(in:includingMuted:)`** reads each topic's newest message in the
  scope: at one priority in an inbox, leaving muted topics out where the inbox does.
  It fetches `time` only, one fetch per topic.
- **`markAllRead(through:)`** marks each topic up to its own cutoff and moves that
  topic's marker to its newest message at or before it. It replaces both
  `markAllRead(in:includingMuted:through:)` and `markAllRead(inSubscriptions:through:)`.
  The scope and the muted rule live in which topics the cutoffs name.
- **The list** keeps the cutoffs from its load in place of `scopeNewestTime`. (**Changed by #127**,
  `83-audit-5-small-fixes.md`: it keeps them with the scope they were read for, and the confirmation takes them
  as it opens. Since #138 a load reads them before its rows, `86-audit-6-small-fixes.md`.) **The
  sidebar** reads them at the tap, for a server by merging each of its topics'.

A server's own times still decide how far its own topic is marked, as they always did
for that topic's own list. That's N7: the server is trusted for its topic's content.

**Why not clamp the cutoff to the device clock**, as the issue suggested
(`min(newest, loadedAt)`). A server whose clock runs a few seconds ahead of the device
sends messages that are "in the future" here. With a clamp, the message the reader is
looking at stays unread after Mark All, in the ordinary case with no hostile server.
An allowance for clock skew would bring back the window it was meant to close,
because a list reloads within a second of any arrival. A future-dated message is also
the server's own to mark: per topic, it's marked with the rest of its topic (the
regression test checks that).

(**Changed by #116**, `74-future-times.md`: a stored `time` is now limited, to the clock plus 30 s.)
**Why not clamp a stored `time`** on upsert, the other suggestion: for #72's reasons
(`40-outbox-and-cap-ties.md`). The time is shown, orders the list and decides the
last-read marker and tombstone expiry.

**Cost.** A load now reads one newest time per topic in All Topics or an inbox, instead
of one for the scope. With 10,000 messages in one of five topics,
`read cutoffs, all topics` is 2.1 ms on the iPhone simulator and 1.4 ms on the Mac
(new baselines in `PerformanceTests`). `reload both panes` stayed under its baseline.

## The last row stored (#140)

Added 2026-12-24. A time can't tell a message that arrives after the cutoffs were read from one that was listed:
ntfy's times are whole seconds, and a push can store a message late with an older time. Such a message was marked
read unseen, and a clear queued for it, for as long as the confirmation stayed open.

**`ReadCutoffs.newestRow` is the highest `persistentModelID` in the store**, read before the times. A row past it
isn't marked, and the last-read marker doesn't go to it. A server's mark merges its topics' cutoffs and keeps the
earliest row.

Checked on macOS 27.3 with a standalone program on a store on disk, because Apple doesn't document it:

- A row stored later has a higher id, from the same context, another one or another process.
- An id isn't used again after the newest rows, or all of them, are deleted.
- Finding the highest among 50,000 rows took 0.5 ms at most.

Two gaps are left, and I5 names them. Both need a time no later than the cutoff:

- **An update sent in the cutoff's own second.** It rewrites its row in place (#6), so the id doesn't change.
- **A save by the extension as the cutoffs are read.** The id is given out just before the save shows. With two
  processes writing nonstop, 27 of 253 reads saw a row appear below the id just read, within about 2 ms.

**Why not the ids at the boundary**, the issue's suggestion: it needs a limit, because a server can put a whole
topic in one second, and it misses a late message with an older time. **Why not a stored-at column:** it needs a
schema change, and says no more than the id does.

## Marked in pages (X-af035b97cf)

Both store methods fetched every unread row in scope at once, whole, and held them
while setting read state and queuing one `PendingClear` per row before one save. All
Topics or a server isn't bounded by the per-topic cap (G3), as search wasn't (#52).

(**Changed by #117**, `75-paged-fetches.md`: the pages come from `forEachPage`, which follows the model
id instead of counting first, and each topic saves at least once.)
Now each topic is marked in pages of `markReadPageSize` (1,000) rows, now `pageSize`:

- **Light rows.** `propertiesToFetch` is the subscription, sequence id, time and read
  fields a clear needs, not the body (up to 32 KB) or the actions.
- **No offset.** A page marked and saved drops out of the unread predicate, so the next
  fetch starts at the rows still unread. A page is saved before the next fetch, and
  small topics share a save. The number of pages is fixed by a `fetchCount` first, so
  a row that somehow stayed unread can't loop forever.
- **Each page saves its read state and its clears together**, so a read is never
  stored without its clear (#28). A failure part way leaves earlier pages marked. The
  old "one save, so the badge moves once" reason didn't need one save: the badge
  follows the sidebar's reload after the whole call (#62).
- `largestMarkReadPage` records the biggest page of the last mark, so a test fails if
  the pages go. Tests lower the page size through the store's `init`, as they do
  `tombstonesPerTopic`.

`mark 7,500 read` got faster: 1.37 s against a 2.4 s baseline on the iPhone simulator,
and 1.85 s against 2.5 s on the Mac.

## Tests

`PondpingTests/MarkAllReadBoundsTests.swift`:

- `X_af035b97cf_marksInPages`: two topics on two servers with a page size of 3. Every
  row is marked, no page holds more than 3, there's one clear per message (a message
  read beforehand isn't queued twice), and both markers move.
- `X_af035b97cf_pagesStopAtCutoff`: pages of 2 still stop at the cutoff.
- `X_91994487c7_listCutoffPerTopic`: server A has a message dated 2100. The list loads
  All Topics, then server B's message arrives. Mark All leaves B's message unread with
  no clear, and still marks A's future message.
- `X_91994487c7_sidebarCutoffPerTopic`: `readCutoffs` for All Topics and the urgent
  inbox (with and without muted topics), and a mark through the urgent cutoffs that
  leaves a later urgent message and another priority unread.

Each was checked by breaking its rule: no `fetchLimit` failed the page test, and one
cutoff for every topic (the newest) failed both cutoff tests.

The tests' one-date form, `markAllRead(in:includingMuted:through:)`, is now a helper in
`PondpingTests/Support/PersistenceSupport.swift`. The app doesn't have it, so app code
can't use one cutoff across topics.

The `issue140_*` tests: a message with the newest one's time, or an older one, stored while the confirmation is
open; the marker; and a server's merged cutoffs. With the row limit undone, or the merge keeping the later row,
its test failed.

## Threat model

Approved by Eric on 2026-12-20. G3 says Mark All as Read marks each topic in pages of
light rows, and I5 says a server's message times decide how far it marks only that
subscription, each topic having its own cutoff. `X_af035b97cf_marksInPages` is tagged
G3, and both `X_91994487c7_*` tests are tagged I5.
