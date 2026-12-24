# One saved record of what each relay holds (#125)

Written 2026-12-23, from the fifth security audit. All three findings held against the code.

## Why it came back

#85 and #102 fixed relay moves one at a time, and this audit found three more. What a relay may hold
was spread over `accepted`, `isSendOwed`, `capacityWait`, `sentTokens`, `pendingUnregisters`,
`lastRegisteredKey` and `unregisterNotBefore`. Some were saved and some weren't, and each move had to
update several of them correctly.

- **X-cc14b005d3:** a topic's removal that failed was remembered only in memory. An iOS background
  launch opens no window, so nothing sent it again while the last success was under 7 days old. The same
  went for the first `PUT` to a new relay, and for the old relay's `DELETE` behind it.
- **F-6cbc21f5a6:** moving back to a relay threw away the tokens it had been sent, so the next move away
  found nothing to unregister.
- **F-f564a2a9a6:** a relay left while its `PUT` was in flight could answer `429`, and the new relay then
  waited out its `Retry-After`, up to 5 minutes.

## The rule

`RelayRecords` keeps one record per relay (`push.relays`, JSON in the app's preferences): the tokens it
may hold, the last registration it accepted (token, topics, time), whether a send is owed, a time before
which nothing is sent, and when the reader left it. `PushRegistrar` **compares each record with what's
wanted and sends the difference**:

- The relay in use should hold the current token and topics.
- Every other relay should hold nothing. Its record goes once it has answered a `DELETE` for each token.

What follows from that:

- **Which relay is in use is worked out from the address each time** (`settle`), not from the move. A
  process that ended between saving the address and telling the registrar changes nothing.
- **A token is saved before its `PUT`**, and `isSendOwed` with it. So a process that ends mid-request
  leaves both behind. Only a 2xx, or another `4xx`, clears `isSendOwed`.
- **Moving back keeps the tokens** and owes a send, because a `DELETE` may have reached the relay.
- **After every answer the address is checked before anything else**, and so before a wait.
- **The `DELETE`'s task includes updating the record.** A `PUT` to the same relay waits for that task.
  Otherwise the late update could take out the token that `PUT` had just saved.

## In the background

`keepFresh` asks APNs for a token when the relay in use has no record, is owed a send, was last accepted
over 7 days ago, or accepted other topics than the ones wanted now. The last one covers a process that
ended before a change was sent at all. It's asked only before a launch has a token: after that, every
store change is already compared.

- **A capacity wait is saved** (#37 kept it in memory). Otherwise each background launch would send one
  more request to a relay that had said not before midnight. A launch still ignores it: the launch's first
  token ends every saved wait, as before.
- **An old relay's `DELETE` no longer waits for this launch's token** when the relay in use is settled. It
  names a saved one. The order after a move is the same: `PUT` first.
- **Not with the empty store that stands in when the real one won't open** (from the front too since #127,
  `83-audit-5-small-fixes.md`). It has no topics, so the
  comparison would have taken every topic off the relay. A launch in front sent then, which #127 stopped.
- **Another `4xx` isn't owed**, as #102 decided. If an earlier `PUT` in the same send had no answer, the
  topics count as unknown, so the next store change sends whatever the set is.

## Limits and the clock

- At most 8 old relays, as before, the first one left going first. 4 tokens each, and the topics (at most
  200 hashes) only for the relay in use. So a ninth move with every relay unreachable still forgets one.
- **An old relay's record is dropped when it looks over 60 days old twice, a day apart**, still without a
  request. A clock set ahead for a moment lost every one before. If the clock was far behind when the
  reader left, the record can still be dropped early.
- A time in the future means the clock was moved back. A last success then counts as stale, a wait as
  over, and the 60 days start now.

## Where it's kept

In the app's own preferences, where the tokens already were: not the App Group, not iCloud, never logged.
The topic hashes are new there. They say less than the store beside them, which has the topics' names.
Nothing about the requests changed.

## Updating

The three old values are read once, at the first launch, and removed after the records are saved.

- Queued `DELETE`s keep their tokens and dates. An entry from before #102 has no token and is dropped, as
  it was then.
- The relay in use is owed one send, because the last build didn't save whether it was accepted. A launch
  sends anyway. A background launch sends once.
- The old success time didn't say which relay it was for. It's used only when that's clear.

**A damaged value:** each record is read on its own, so one bad one doesn't take the others with it. What
can't be read is dropped. If that was the relay in use, it counts as never registered, and the next launch
or background refresh sends everything. An old relay then forgets the device after 60 days. A saved
address must still pass `RelayClient.normalizedURL`.

## Found on the way

- **Another spelling of the same relay** (`:443`, a capital, a trailing dot) counted as a move. Since #102
  put the `PUT` first, the `DELETE` that followed unregistered the device from the relay in use, until the
  next launch. Relays are now compared by `WebOrigin` and path (`isSameRelay`).
- **After a move to a relay at capacity**, Settings said "Notifications keep working" on the strength of
  the old relay's success. It now says new topics won't get notifications yet.

Left alone:

- `http` and `https` on one host count as two relays, though they may be one.
- A new relay that calls the registration a bug is sent it again at every background refresh, because it
  never accepted one. Before, the old relay's success could put that off for up to 7 days.

## Tests

`RelayRecordsTests`, named after the findings. `everyOrder` runs 60 seeded sequences of moves, new tokens,
relaunches and failures against a stub that tracks what each relay holds. At each request it checks that
a relay that may hold a token has a saved record of it, and at the end that only the relay in use holds one.
Each fix was undone in turn, and its test failed.
