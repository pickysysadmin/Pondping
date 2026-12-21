# When iOS's background time runs out (#89)

Written 2026-12-21. Found in a read-only code review, and confirmed from the code.

## The problem

iOS gives a `BGAppRefreshTask` about 30 seconds. When they're up, SwiftUI cancels the
`.backgroundTask` closure, and marks the task complete only when the closure returns. Apple's
`setTaskCompleted(success:)` docs say that not completing in time may get the app killed.

`SyncEngine.refresh()` awaits an unstructured `Task`, so the cancellation reached nothing. The
catch-up ran on, up to 120 s a server (#81), and the outbox, prune, push and attachment steps
followed. One server that never answers was enough.

**Not proven:** the issue also suspected `0xdead10cc`, iOS killing an app suspended while it
holds a lock on a file in the App Group. No crash log has been seen. The fix makes that less
likely for catch-up, but wasn't made for it.

## The fix

- **`SyncEngine.refreshUntilCancelled()`** is what background refresh calls. Cancelled, it
  cancels the shared refresh and waits for it to end, which takes as long as a store write
  already under way. If the reader asked for the same refresh, whichever came first, it leaves
  the refresh running and returns at once.
- **`refresh()` still ignores its caller's cancellation.** SwiftUI cancels a `.refreshable`
  action when its view goes away, so passing it through everywhere would have made opening
  another topic abort a pull-to-refresh.
- **A refresh that starts while a cancelled one is ending** waits for it and then starts its
  own, so opening the app at that moment still refreshes.
- **A topic's batch is written whole or not at all.** The check is between the poll and the
  write. Stopping inside a batch could move the `since=` marker past a delete or clear that
  was never applied.
- **The server being polled when time ran out goes last next time**, like one that hit its
  deadline (#81). iOS's limit is shorter than the deadline, so otherwise a dead server would go
  first and use up every background refresh. It isn't shown as failed.
- **A cancelled refresh doesn't reload the panes.** The reload can send to the relay and start
  a download sweep. Coming to the front reloads them anyway. The badge can lag until then.
- **`BackgroundRefresh` takes a list of steps** and starts none once cancelled. A `.stopping`
  step ends by itself and is awaited (catch-up, prune, downloads). A `.leaving` step isn't
  waited for past the cancel (the two outboxes, the push registration): it may be shared with
  the app in front, and waits on continuations that ignore cancellation. What it hadn't sent
  stays queued.
- **The next refresh is requested first, not last**, so one that's cut short can't end the
  chain.

`beginBackgroundTask` around refreshes started in front was left out. It needs a crash log
that shows it's wanted.

## Tests

`BackgroundRefreshTests` covers the steps. `SyncEngineTests`, under "Running out of background
time", covers the stop, the late answer that isn't stored, the shared refresh in both orders,
and a cancelled pull-to-refresh carrying on. The real expiry on a device wasn't exercised.
