# One server's time, and servers that were removed (#103)

**Mostly replaced by #114** (`72-server-lanes.md`), later the same day: servers no longer take turns, so the
marks, the order, the budgets, the sweep's turns and `isFollowed` are gone. Section 3 stands, and so do the
short limits for the outboxes and the relay. The rest is kept for why it was there.

Written 2026-12-22, from the fourth security audit. All 12 findings held against the code. Two
pairs were one defect seen twice, and most of the rest came down to two problems.

## 1. "Slow" only meant "ran past a deadline"

Catch-up, the outboxes and the attachment sweep each decided for themselves who was slow, and only
outlasting a deadline counted. A server that answered, failed or was cut off by iOS just before it
was never slow, so it went first every time. The marks were also lost when the app quit.

**`ServerTime` is shared by all of them.** What counts now is the time a server *used*, however its
work ended.

- **Slow is half the deadline or budget, or 10 s**, whichever is less. It only decides the order:
  slow servers go after the others. An honest server with a lot to send loses its place, not its
  messages, and a quick run gives the place back.
- **Marks are saved** in the app's preferences (`sync.slowServers.*`), because iOS often launches the
  app only for a background refresh. They're dropped with the server.
- **Marks are kept per kind of work.** Otherwise a server that polls quickly but trickles its files
  would be cleared by every catch-up.
- **The one marked longest ago goes first among them**, so two slow servers take turns at being last.
- **When iOS ends a catch-up or a sweep**, the server being visited is marked only if it was slow or
  no other used more time. This replaces "the server being polled goes last" in
  `53-background-time.md`: that was often the one after the slow one.

### A budget for each server

A deadline per request or file bounds one of them, not a server with hundreds.

- **An outbox drain gives a server 60 s.** After that its rows wait for the retry. That isn't a
  refusal, so it doesn't lengthen the backoff.
- **An attachment sweep works in turns.** Every server that isn't slow shares the first. A server that
  uses 60 s gets another turn later instead of being dropped for the pass, because an honest one with
  large files uses that much too. Each slow server has a turn of its own. After a slow turn, the sweep
  starts again if new files are waiting.
- **A failure that took a long time counts as a stall.** The session's idle timeout (60 s) comes before
  most files' deadline, and used to look like any other failure.

### Short limits in the background

iOS gives a refresh about 30 s, and one server's catch-up alone was allowed 120 s. While a
background refresh runs on iOS, `ServerTime.isShort` is set:

| Step | Limit |
|---|---|
| Catch-up | 5 s a server, 10 s in all |
| Each outbox | 3 s, and 3 s a request |
| The relay | 10 s, as before (#102) |
| Attachments | 10 s a file while other servers' may be waiting; a slow server's own turn has the rest |

- **If every step runs out, about 4 s are left for downloads.** That takes a slow relay as well as slow
  servers. A slow server alone leaves more than half the time.
- **A server cut off by a short limit isn't shown as unreachable**, and its file isn't marked failed.
- **A reader who opens the app during one** gets the full deadline for whatever was cut short.
- **The trade-off:** a backlog that needs more than 5 s to download no longer arrives in the
  background, because a poll that's cut off is thrown away. It arrives when the app is opened. (Since #114 the
  batches stored before the cut are kept, `71-streamed-polls.md`.)
- **Not on the Mac**, whose scheduler has no such limit.

## 2. Work already under way didn't notice a removal

A refresh, a drain and a sweep read their list of servers once, and a slow server can stretch each
to minutes. One removed meanwhile kept getting requests, and a refresh even reopened its stream.

**`SubscriptionStore.isFollowed` is asked before every poll, send and automatic download.** The
refresh also reads each server again before its turn, and once more before it reopens streams. The
sweep checks the message too, which also skips a file the extension fetched meanwhile.

A request already sent isn't cancelled. It ends at its own deadline, and its answer isn't stored.

## 3. A push stored as its topic was removed (X-8c0c495679)

The extension checks that the topic exists and then saves, in its own process. A removal in between
left a message that nothing reached, because everything that deletes in bulk goes topic by topic.
`prune` now deletes messages, queued clears and tombstones whose topic is gone. It runs at launch,
whatever the retention setting. Making the check and the save atomic across two processes isn't
possible with SwiftData.

## Tests

`ServerTimeTests`, named after the findings. The threat model gained **I6f** (removed servers), and
**I6b** and **G3** were extended.
