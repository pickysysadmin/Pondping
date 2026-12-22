# Subscribing doesn't wait for messages (#91)

Written 2026-12-21. Found in a read-only code review, and confirmed from the code.

## The problem

The Subscribe sheet and the account import (#79) stayed up until the new topics' catch-up
had finished. That catch-up skipped the per-server deadline from #81, so a server that
trickled its answers held them for up to a minute a topic.

The import had a second wait, before the catch-up. It checks access to each topic in turn,
and lets a network failure through on purpose, so the topic is added and syncs later. A
server that had stopped answering, such as a LAN server away from home, cost one timeout for
every topic.

## The fix

- **`SyncEngine.didSubscribe(_:serverID:)` doesn't wait.** It starts the reload that shows
  the topics and returns the catch-up's task, which only the tests wait for. Bounding the
  wait instead would still have held the sheet for up to two minutes.
- **The reload isn't waited for either.** The app's reload ended with the relay registration,
  so a slow relay would have held the sheet too. Since #102 the reload doesn't wait for the
  relay.
- **The catch-up goes through `catchUpWithinDeadline`**, as in a refresh. A server that runs
  out shows as unreachable unless its stream is live, goes last in the next refresh, and
  its stream still reconnects with the new topics.
- **One server a call, said in the signature.** It used to take the first topic's server and
  silently drop topics on any other.
- **An import's access checks share one deadline**, `NtfyClient.requestDeadline` (60 s), the
  most a single subscribe's check can take. They also stop at the first topic that can't
  reach the server. The topics left are added unchecked. One the account can't read is then
  flagged by the catch-up, as in any refresh.
- **Stopping at the first failure isn't enough alone.** A trickled poll is cut short and what
  arrived is kept (`.truncate`, `47-slow-servers.md`), so its check takes a minute and
  succeeds.
- **Only "can't reach the server" stops the checks.** A 500 on one topic says nothing about
  the next, and answers quickly.

A single subscribe still waits for its one access check, up to 60 s, because a 401 or 403
has to show while the sheet is open. Cancel closes the sheet meanwhile.

## Tests

- `SyncEngineTests`: `subscribeToSlowServer`, `slowSubscribeWhileLive`.
- `SubscriptionManagerTests`: `subscribeDoesNotWaitForCatchUp`.
- `AccountImportTests`: `slowServerImport` (the first check answers, so only a shared
  deadline passes), `unreachableServerImport`, `serverErrorKeepsChecking`.
