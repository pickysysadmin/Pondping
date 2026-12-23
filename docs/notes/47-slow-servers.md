# One slow server held up the others (#81)

Written 2026-12-20, from the third security audit's findings F-a865219ce5,
F-ba47405925, X-910520f363 and F-975d6dd6ed. All four were checked against the code
before fixing, and all four held.

## The root cause

Every request's `timeoutInterval` counts **idle** time. A server (P5), or someone on the
path to an `http` LAN server (P4), that sends one byte every few seconds never trips it.
Nothing else set a wall-clock limit: `NtfyClient` used `URLSession.shared`, whose
`timeoutIntervalForResource` is the platform default of seven days, and the relay's
session was the same. `boundedData` said so itself ("a steady trickle never times
out"), but #48 only fixed the memory side.

Four places did work for several servers through one slot, so a trickle on one server
held up all the others:

| Where | Before | Finding |
|------|--------|---------|
| `SyncEngine.performRefresh` | polls servers one after another; pull-to-refresh, `BGAppRefreshTask` and the Mac's scheduler all join the same refresh, and read sync, delete sync and prune run after it in the background | F-a865219ce5 |
| `AttachmentDownloader.sweep` | one automatic download at a time, newest first, each bounded only by the session's 30 minutes | F-ba47405925 |
| `PushHealthCheck.run` | one check at a time for the whole app; the publish step had no deadline | X-910520f363 |
| `OutboxSender.drain` | one clear or delete at a time; a server was deferred only when it *refused* (#72), never when it didn't finish | F-975d6dd6ed |

## The fix: two layers

**1. Every bounded read has a wall-clock deadline.** `URLSession.boundedData` takes a
required `deadline: Duration`, so no caller can leave it out. A timer task cancels the
data task when the deadline passes, and the read ends the way it would at its byte
`limit`:

- `.truncate` hands back what arrived, marked truncated, if the headers did. A poll
  keeps its complete lines and the `since=` marker carries on from the last one, as at
  `pollBodyLimit`. For a clear, a delete or the account check, only the status matters,
  and it's there.
- `.fail`, or no headers yet, throws `URLError(.timedOut)`. Sync shows that as
  "Can't reach server", and the outbox treats it as "try later".

The deadlines are `NtfyClient.requestDeadline` (60 s, which moves a whole 16 MB poll at
about 2 Mbit/s), `RelayClient.deadline` (30 s) and `MessageDetailView.actionDeadline`
(60 s, the same as the action session's resource timeout).

**Why not `timeoutIntervalForResource` on the ntfy session**, which the audit suggested
first: `NtfyClient` streams on the same session, and a stream has to stay open for hours.
A second session just for requests would have worked, but the extension passes its own
session, tests pass the stub's, and a deadline on the read covers every session without
anyone having to remember to configure it.

**2. Each multi-server step has a deadline, and a server that runs out goes to the
back.** `withDeadline` (`Networking/Deadline.swift`) races an operation against a sleep
in a task group, cancels the loser and throws `URLError(.timedOut)` if the sleep wins.
The first layer caps one request. This layer caps a step made of several, such as a
server with twenty topics:

- **Catch-up:** `SyncEngine.serverDeadline`, 120 s a server. A server that runs out
  keeps what its finished topics brought, shows as unreachable unless its stream is
  live, and goes last in the next refresh (`slowServers`), so it costs the others at
  most one deadline. Servers still run one after another, not all at once, because each
  poll can hold up to 16 MB in memory (#48). Running ten at once risked the jetsam kill
  #48 was about.
  Since #114 a poll is stored as it arrives and no longer holds 16 MB (`71-streamed-polls.md`). Eric
  approved replacing this rule with a lane for each server on 2026-12-22; until those are built, servers
  still take turns.
  The catch-up after a subscribe skipped this until #91 (`54-subscribe-without-waiting.md`).
- **Attachments:** automatic downloads get `AttachmentDownloader.automaticDeadline`:
  a minute plus `maxBytes` at 256 KB/s, never past 30 minutes. A server whose download
  runs out sits out the rest of the pass, and its files go after every other server's
  in later passes for the rest of the launch. The file shows "The server sent it too
  slowly to download by itself." and isn't tried again automatically this launch, like
  any failed automatic download. A tap keeps the session's full half hour, because the
  reader is waiting for that file.
- **Push check:** `PushHealthCheck.defaultStepDeadline`, 30 s each for the relay
  registration and the publish, so the app-wide slot is always freed.
- **Outbox:** `OutboxSender.defaultSendDeadline`, 30 s a clear or delete. A timeout is a
  `URLError`, which already meant `retryLater`, so the server joins `deferredServers`
  (#72) and the other servers' rows still go.

`withDeadline` only works for an operation that ends when cancelled. Every `URLSession`
read here does (`boundedData` cancels its task, and `AsyncBytes` ends), and the stub's
gates in the tests sleep, which throws on cancel.

**Extended by #103** (`64-server-time.md`): slow now means time used, not only a missed deadline, and
the order is kept across launches.

## What the tests found

- **A held-open response with no `Content-Type` never delivers its headers.**
  URLSession waits for 512 bytes, or the end of the load, to sniff the type. So a
  trickled body with no `Content-Type` times out instead of being truncated, even for
  `.truncate`. That's right for a hostile server: there's no status to keep. ntfy sends
  `Content-Type` on every route, so a real slow poll is truncated as intended. The stub
  exchanges in `HostileServerTests` set one, and say why.
- `StubExchange.holdsOpen` stands in for a trickle: the stub delivers its chunks and
  then neither finishes nor fails until the task is cancelled. `StubNtfyAPI.pollGate`
  and `sendGate`, and `FakeAttachmentFetcher.stall`, do the same one level up.
- Every new test has a one-minute `.timeLimit`, so a regression fails instead of
  hanging the suite.

## Tests

| Finding | Tests |
|---------|-------|
| F-a865219ce5 | `HostileServerTests.f_a865219ce5_boundedReadFails`, `_boundedReadTruncates`, `_pollKeepsCompleteLines`; `SyncEngineTests.f_a865219ce5_slowServerDoesNotStallRefresh` |
| F-ba47405925 | `AttachmentDownloaderTests.f_ba47405925_slowServerDoesNotStallSweep`, `_deadlineScales` |
| X-910520f363 | `HostileServerTests.x_910520f363_publishTimesOut`; `PushHealthCheckTests.x_910520f363_slowPublishFreesTheSlot` |
| F-975d6dd6ed | `ReadSyncTests.f_975d6dd6ed_slowServerDoesNotStallDrain` |

The tests that fail when the rule breaks are tagged `// THREAT-MODEL I6b`, the
invariant Eric approved for #81: one server's slow answers delay only its own work.
`_deadlineScales` isn't tagged, because it only checks the arithmetic. The tags were
proved by making `withDeadline` and `boundedData`'s timer never fire, which turned every
tagged test red.
