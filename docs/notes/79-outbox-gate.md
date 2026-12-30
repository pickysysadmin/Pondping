# Nothing is sent before its topic is caught up (#123)

Written 2026-12-23, from the fifth security audit. All six findings held against the code.

A read clear or a server delete names a whole sequence. One that goes out before an update to that
sequence was fetched marks the update read, or deletes it, on every device. Storing the update cancels
the queued row, so the update has to be fetched first.

## Why it came back

#99 kept a set of servers **known to be waiting**, and anything not in it was sent. The audit found four
moments nobody had listed: a background refresh cut short, a stream reconnecting, timers while the app
is away, and read clears, which never waited at all. Two more findings came from rows matched by
sequence alone, so a sent one couldn't be told from a newer one.

## The rule

**A topic's outboxes are closed unless it was caught up since the last gap** (`OutboxGate`, asked through
`SyncEngine.holdsOutbox`). Taps, timers, an undo window closing and a refresh only ask for a drain. A
path that forgets the rule sends nothing.

| Moment | Queued rows |
|---|---|
| Launch, coming to the front, a stream connecting | Closed |
| The catch-up after the stream's `open` is over | Open for the topics that finished it, while the stream lasts |
| The stream drops, or gives up | Closed at once, not at the reconnect |
| Leaving the front | Closed. The undo and retry timers still fire, and send nothing |
| A refresh with no stream connected, in the background or not | Open for 30 s from each topic's own poll |
| The end of a background refresh | Closed: iOS may suspend the app |
| A live message that couldn't be stored | That topic closed |
| A Mac that slept with its streams open | Closed, and the streams are opened again |
| 401, 403, or 400 for every marker | Open: no catch-up will ever come (`60-sequence-order.md`) |
| 403 because the terms of service aren't accepted (#145) | Closed until a catch-up works: one will, once they are |
| Unreachable, 5xx, 429, any other refusal | Closed until a catch-up works |
| An address that's now refused (#121) | The rows are dropped. The server isn't contacted |

- **A topic, not a server**, which the issue proposed. An update only cancels rows of its own topic. One
  server-wide "finished" would have let a topic whose polls keep failing hold up all the others. ntfy
  allows a burst of 60 requests, so with more topics than that a server's catch-up may never finish in
  one go.
- **Finished means fetched to the end.** A catch-up cut short, or stopped after four polls, leaves its
  unfinished topics closed, whoever cut it short.
- **A gap during a catch-up wins.** Each poll takes a ticket first, and one from before the gap opens
  nothing.
- **During the stream's own catch-up nothing opens until all its topics are done**, because what the
  stream brings meanwhile isn't read yet. With the server's deadline on that catch-up (#127), the ones done
  open when it's over, however it ended, and the cut-off ones stay closed.

## It can't stay closed for good

A stream can stay up for days on a Mac. If a topic's poll failed at the start, nothing polled it again.
So **a failed poll is now tried again while the stream is up**, after 30 s, 60 s, 2, 5, then every 10 min,
until it works. `61-sync-marker.md` said there was no timer. This also fetches what the topic missed. A
backlog cut off after four polls isn't tried again: each try could be another 64 MiB.

**A refresh during the stream's catch-up was a way around that** (#139, F-d71aabb7a5, audit 6). It could open a
topic for 30 s only, because the stream wasn't being read yet. If the stream's catch-up then failed before
that topic, nothing made it lasting, and the retry skipped it because it was no longer behind. Now, when the
stream's catch-up is over, **every topic that isn't behind opens for as long as the stream lasts**, whoever caught
it up and whether or not its 30 s have run out. That's safe because only a complete poll that began after the
stream connected clears `topicsBehind`. The ticket is from the last gap, so a later gap still wins. Polling those
topics again on the retry timer would have worked too, at the cost of a poll that isn't needed.

## Which row

`OutboxItem.row` is a `PendingClear`'s own id in the store, or a tombstone's message id and `deletedAt`.
No schema change: a cancelled clear is deleted, and its id isn't given to another.

- **Asked just before each request** (`MessageStore.isQueued`), which also sees what the extension
  stored from its own process.
- **Only that row is finished.** One queued since, for an update the reader also read or deleted, is sent.

## What it costs

- **Mark as Read on a notification** usually reaches the reader's other devices later: at the next
  background refresh that gets to the topic, or when the app is opened. iOS decides how often it
  refreshes. With Background App Refresh off, it's when the app is opened.
- **On a Mac with its window closed**, up to half an hour, the background refresh's interval.
- **A long queue drains more slowly in the background**, because a retry after a 429 is held until the
  next refresh.
- In front, it's a moment after the stream connects.
- **While a stream can't connect but polls work**, as behind a proxy that buffers it, rows go only in the 30 s
  after a refresh.

## Left over

- **An update published after the catch-up and before the request** can still be lost. ntfy has no
  conditional delete or clear. The same goes for one that has arrived but isn't stored yet, and one on a
  connection that died without a word, which the stream notices after 90 s. "Not stored yet" can be the whole
  120 s of the stream's catch-up, because no event is taken from the stream until it's over (F-f1016011b6).
- **The stream's buffer overflowing** (`38-floods.md`) reconnects without a poll, and doesn't close the
  gate. Closing it would need a poll each time.

## Tests

`OutboxGateTests`, named after the findings, and `AppWiringTests` for how the app connects it. Each fix
was undone in turn, and its test failed. The sleep is simulated: no Mac was put to sleep.

Checked once against ntfy 2.38.3 in Docker, with two messages updated while the app was away. Without the
gate, the clear and the delete went out first, and the app then showed one update as read and never showed
the other. With it, both updates arrived unread, and only the rows without an update were sent.
