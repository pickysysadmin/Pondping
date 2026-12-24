# A lane for each server (#114)

Written 2026-12-22. Four security audits kept finding new ways for one slow server to hold up the
others, because catch-up, the outboxes and the attachment sweep each visited servers in turn. Each fix
added a deadline, a budget or an order. Now servers don't wait for each other, and the order, the
budgets and the saved "slow" marks are gone. Eric approved replacing the turn-taking rule in
`47-slow-servers.md` on 2026-12-22.

## What a lane is

`ServerLanes` (one instance, made in `AppEnvironment`) holds the work under way for each server.

- **`run(server, topic:)`** runs a request in the lane. It ends with the lane, the topic or its caller.
- **`close`** cancels that work and refuses anything new. `SubscriptionManager.removeServer` and
  `unsubscribe` call it right after the store has deleted the row. Closed ids are remembered, because
  work that read its list of servers earlier can still arrive. Ids are never reused, so adding the server
  again isn't affected.
- **It replaces `isFollowed` before each request** (#103), which every new caller had to remember. The
  push check's publish and an import's access checks never had it.

Each kind of work still has its own loop, now one task a server:

| Work | In the lane |
|---|---|
| Catch-up | Topics one after another, 120 s a server, or 8 s in a background refresh on iOS (it was 5 s a server and 10 s in all) |
| Each outbox | A drain, a retry timer and a failure count for each server, 30 s a request |
| Automatic downloads | One file at a time, newest first, each with `automaticDeadline` |
| Push check | The publish. One check still runs at a time, for the whole app |
| Subscribe, import | The access checks |

The relay isn't a lane. `PushRegistrar` keeps its own rules (`63-slow-relay.md`).

## What servers still share

**There's no limit on how many servers work at once.** Any such limit is one that stalled servers can
fill. What's limited is what costs something on the device:

- **Memory: `NtfyClient.pollWork`** lets two polls decode and store at a time. It's taken for each piece
  that has arrived and never while waiting for the server. While a poll waits for it, its download is
  paused (`71-streamed-polls.md`).
  Peak above idle for a whole refresh, each server sending 5,000 messages of 4 KB (one run each, on a Mac,
  Debug, servers on the same Mac): 28 MB with one server, 55 MB with five, 92 MB with ten. So it still grows by
  about 7 MB a server. Not measured on an iPhone.
- **Disk: reservations.** An automatic download reserves the most it may write, so two servers can't
  count on the same free space (#71). A file that would fit if not for a reservation waits, and its
  server's sweep starts again when one is given back. Its cap isn't lowered instead, because a file that
  declares no size would then fail for the rest of the launch. `downloadPending()` waits for those restarted
  sweeps too, or iOS would suspend the app during one and the file would count as failed (#33).

## Delays we accept

- Background refresh takes its steps in turn, so a stalled server can use up a step's limit before the
  next step starts: 8 s, then 3 s for each outbox, then 10 s for the relay.
- A pull-to-refresh ends with the slowest server. The other servers' messages show as they arrive.
- With little disk room left, or downloads set to No Limit, stalled downloads can hold all the room until
  their deadlines (30 minutes at most).

## Kept from the old rules

- A deadline on every read and every step (`47-slow-servers.md`).
- Queued deletes, and since #123 read clears, wait for their own topic's catch-up (#99, `79-outbox-gate.md`).
- A refusal stops only that server's rows (#72).
- "Slow to respond" in Settings (#111). `ServerTime` is now only that threshold and `isShort`.

## Tests

`ServerLanesTests`, and `ServerTimeTests`, whose findings are now checked by whether other servers get
served, not by the order. Tests that delete a server straight from the store also close its lane, as the
app does; `ServerLanesTests.managerCloses` checks that the app does.
