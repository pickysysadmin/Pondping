# Floods that built up work in memory (#70)

The second security audit (2026-12-18, run 2) found three ways for a hostile party to make
the app pile up work in memory until jetsam killed it, or keep the main actor busy. All
three were confirmed against the code before they were fixed.

| Finding | Who | What piled up |
|---|---|---|
| F-8460456293 (medium) | a server the reader added (P5), or P4 on an `http` LAN server | decoded stream lines, in two unbounded `AsyncStream` buffers |
| X-ed0ad5db3f (low) | the same | one suspended task per streamed message, each awaiting the running attachment sweep |
| F-8bc93b04f3 (low) | any other app on the device (P6) | one full reload per Darwin `storeDidChange` post |

## The stream: pulled, with one bounded buffer

**Before.** `NtfyClient.stream` read the socket as fast as the server wrote and yielded
each decoded line into an `AsyncThrowingStream` with the default unbounded buffer.
`NtfySubscription` ran its reconnect loop in a task of its own and yielded every event into
a second unbounded `AsyncStream`. Sync, the only consumer, awaits a catch-up poll on the
first `open` and then one SwiftData write per message. Nothing slowed the reader down, so
a server sending faster than that, or holding the catch-up poll open with a trickle, grew
memory without limit. The 1 MiB line cap (I3) bounds one line, not how many wait.

**Now.**

- `NtfySubscription.events()` is `AsyncStream(unfolding:)`. Its reconnect loop (an actor,
  `Pump`) runs one step each time the consumer asks for the next event, so it never holds
  anything for a consumer that's busy. The return type stayed `AsyncStream<Event>`, so
  `NtfyAPI`, `SyncEngine` and the test stubs didn't change.
- `NtfyClient.stream` buffers at most `streamBufferLimit` lines (`maxBufferedStreamLines`,
  64): `.bufferingOldest`, and when `yield` reports `.dropped` the stream ends with the
  new, retryable `NtfyError.streamOverflow`. That closes the connection. Dropping the line
  and reading on would leave a gap the reconnect couldn't see.
- The `since=` marker moves only when the pump hands a message to the consumer. The lines
  still buffered when the overflow came are handed on first, so the marker ends at the
  last one before the dropped line, and the reconnect asks the server for everything
  after it. No message is lost and none is applied twice.
- An overflow after the connection has handed on a message reconnects **at once**, with
  no backoff and no `.disconnected` event. The consumer has just asked for more, so it's
  ready, and the server's link was fine. The consumer's own pace sets how often this
  happens. An overflow before any message was taken (a flood of keepalives) is the
  server's doing and goes through the backoff like a drop, so it can't spin.

**Why 64.** At the 1 MiB line cap, 64 lines is at most 64 MiB, which a phone survives;
at ntfy's default 4 KB message size it's about 256 KB. A legitimate burst larger than the
buffer (a replay after a long disconnect, while sync is still storing) costs one reconnect
per 64 messages it falls behind, each from the right marker. Raising the limit trades
memory under attack for fewer reconnects in that case.

**Why not backpressure all the way to the socket.** Without a buffer at all, the reader
would stop reading and leave the data in `URLSession`. Whether `URLSession.AsyncBytes`
then stops reading the socket isn't documented, so its buffer might grow instead.
Ending the connection on overflow is bounded whatever the system does. The connection
also only opens when the consumer first pulls, a little later than before. Nothing
depended on the earlier timing: `SyncEngine`'s comment about opening early concerns the
test stub, which builds its own stream.

## Sweep requests: `requestSweep()`

**Before.** After every streamed message, `syncDidChange` started
`Task { await attachments.downloadPending() }`. While a sweep runs, `downloadPending()`
marks it to go round again and then **awaits** it. A server can keep a sweep running as
long as it likes, by trickling attachment bytes under the 60 s idle timeout (up to the
30-minute resource timeout) or by sending new attachment messages that send the sweep
round again. So each applied message left one more suspended task.

**Now.** `AttachmentDownloader.requestSweep()` is synchronous: it starts a sweep, or marks
the running one, and returns. Sync, the extension's reload, `startAttachments` and
`retentionDidChange` use it. Background refresh still awaits `downloadPending()`, because
it has to (#33, `20-background-attachments.md`). Two old races went too:

- The sweep task now clears `sweepTask` itself, in the same main-actor step as its last
  check of `needsAnotherSweep`. Before, the awaiting caller cleared it after a hop, so a
  request landing in between marked a finished task and was lost.
- A sweep whose store reads came back empty used to `return` from inside its
  `repeat … while needsAnotherSweep` and drop a request that arrived during those reads. It
  now `continue`s, which in a repeat-while goes to the condition.

## The Darwin signal: coalesced and spaced

**Before.** `StoreChangeSignal`'s handler started `Task { await extensionDidChangeStore() }`
for every post, and each one reloaded both panes (a 500-row fetch with markdown parsing),
the menu bar, the badge (with `DeliveredNotifications.removeRead`) and a sweep. Darwin
notification names are global and carry no sender, so any app on the device can post
`ca.pickysysadmin.Pondping.storeDidChange` as often as it likes.

**Now.** The reload goes through a second `CoalescedReload`, `extensionReload`, separate
from the panes' because it does different work: the push check, the sweep, and no relay
update. Two additions to `CoalescedReload` made this possible:

- `request()`: asks for a run and returns, leaving no waiter. The signal handler calls it
  directly, so a flood of posts creates no tasks at all.
- `minimumInterval`: a run starts no sooner than that after the previous one ended
  (measured from the end, with `ContinuousClock`). Folding alone wasn't enough. A steady
  stream of posts timed just past each run's end still got back-to-back reloads. The
  extension's reload uses 1 s. A real extension posts once per push, so the reader never
  sees the delay. A second push within that second shows up to a second later.

`extensionDidChangeStore()` (from `didBecomeActive` and the Mark as Read action) now awaits
the same coalesced reload, so it can wait up to a second longer than before.

The signal is still unauthenticated. A Darwin notification has no payload and no sender,
and it only ever means "look again", so the most a forger can do now is one reload a
second while Pondping is running.

## Not changed

- `SyncEngine.runStream` still starts `Task { await didChangeStore() }` per message. Each
  one waits in the panes' `CoalescedReload` only until the next reload finishes. That's
  local work the server can't stretch, and the number of messages applied per reload is
  now bounded by the consumer's pace. (Since #105 those reloads are also 250 ms apart,
  `66-bounded-work.md`.)

## Accepted: repeated catch-ups after an overflow (#139, F-2481bb9c4f)

After an overflow the stream reconnects at once, and each reconnect starts another catch-up for a topic that's
still behind, up to 120 s, during which no live message is taken (#127). So a publisher who keeps a topic behind
and floods it can hold back the server's other live messages again and again. They arrive late, in small groups.
None of those are lost, and other servers aren't affected. The flooded topic itself can miss its oldest messages
past ntfy's 10 MB cap (`61-sync-marker.md`).

Eric decided on 2026-12-24 to **document this and not fix it**. It takes a sustained flood and a backlog that one
catch-up can't finish, and changing the reconnect logic risks more than it fixes.

## The invariant

I3 now covers the buffer as well as the line cap (approved by Eric on #70): at most
`NtfyClient.maxBufferedStreamLines` decoded lines wait for sync, and past that the
connection ends and reconnects from the last message taken. Its "Enforced:" list adds
`maxBufferedStreamLines` and `NtfySubscription.swift` `events`. The two stream tests are
tagged `// THREAT-MODEL I3`. Both failed when the client's buffer was made unbounded
again: one got no `streamOverflow`, the other made only one request.

## Tests

| Finding | Test |
|---|---|
| F-8460456293 | `HostileServerTests` `f_8460456293_streamBufferIsBounded`: a consumer that doesn't take lines gets 4 of 200, then `streamOverflow`, on one request. `NtfySubscriptionTests` `f_8460456293_floodReconnectsFromLastTaken`: 40 messages to a consumer that stops after `open`, from a stub that replays from `since=`. Every message arrives once, in order, over more than one connection, each reconnect from the last message taken, with no backoff and no `.disconnected` |
| X-ed0ad5db3f | `AttachmentDownloaderTests` `x_ed0ad5db3f_requestsFoldIntoTheRunningSweep`: 500 requests while a download is held fold into one more pass that fetches the new attachment with no further call |
| F-8bc93b04f3 | `CoalescedReloadTests` `f_8bc93b04f3_requestsFold` (1,000 `request()` calls during a run cost one more run) and `f_8bc93b04f3_minimumInterval` (the first run isn't delayed, the next waits out the rest of the interval, and a flood shares it) |
