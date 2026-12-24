# Nothing waits for the relay (#102)

Written 2026-12-22. Ten findings from the fourth security audit, all confirmed in the code
before fixing. They came down to three problems.

## 1. Unrelated work waited for the relay

A registration can take a quarter of an hour: three retries, each after a `Retry-After` of
up to 300 s, and up to 30 s a request. These waited for it:

- **the panes' reload**, and so every refresh, stream and streamed message
- **the return to the front**, before it opened the live streams
- **background refresh**, before it downloaded attachments
- **the push check**, whose 30 s deadline couldn't end it

What changed:

- **`AppEnvironment` starts the relay's work and moves on**, in the reload and in
  `didBecomeActive`.
- **Background refresh waits at most 10 s for it** (`BackgroundRefresh.relayLimit`, through
  `.leaving(atMost:)`). What's left carries on beside the downloads. It isn't started and
  forgotten, because iOS suspends the app soon after the handler returns.
- **`waitUntilIdle` ends when its caller is cancelled.** It was a `CheckedContinuation`, which
  ignores cancellation, and `withDeadline` waits for its operation to end.
- **Passes run in a task of their own.** They ran in the task of whoever asked first, so the
  check's deadline could abort a send that others had joined.

A check started while a registration is waiting to retry now fails after 30 s. It used to
spin for minutes.

## 2. Old relays held up the new one

This changes two decisions from #85 (`51-relay-moves.md`). Eric approved both on 2026-12-22.

- **The new relay's `PUT` goes first**, then the old relays' `DELETE`s. It was the other way
  round, so each old relay could delay the new registration by 30 s. The `DELETE`s also go
  after the `PUT`'s first failure, so a new relay that's down doesn't hold them back.
- **`DELETE`s run beside registrations**, one at a time. The two never overlap for the same
  relay: a `DELETE` isn't sent while a `PUT` to that relay is under way, and a `PUT` waits for
  a `DELETE` to that relay to end. Otherwise moving back could unregister the relay in use.
- **Moving ends the old relay's retry wait.** A `PUT` already sent isn't cancelled, since the
  relay may have applied it, so a move can still wait up to 30 s for its answer. Until #125 it
  then also waited out that answer's `Retry-After`.
- **A failed `DELETE` always waits 15 minutes**, even after `Retry-After: 0`.
- **A `DELETE` names the token that relay was sent.** It used the current one, so after APNs
  replaced the token, the old relay learned the new one and kept the old one registered.
  - The tokens sent to the relay in use are saved in the app's preferences
    (in that relay's record since #125, `81-relay-records.md`).
  - They're saved before the `PUT` goes out, because its answer may be lost. More than one is
    kept only until a `PUT` is accepted.
  - A relay that was never sent a token gets no `DELETE`.
  - A queue saved by an earlier build has no tokens, so it's dropped. Those relays forget the
    device after 60 days.

## 3. A failed send was forgotten

If the `PUT` that dropped a topic failed, coming to the front didn't send it again, and the
relay kept pushing that topic. If the relay had applied a `PUT` but its answer was lost,
going back to the earlier set was skipped as unchanged.

- **`isSendOwed` is set by a retryable failure and cleared by a success.** While it's set,
  `retryIfDue` sends, and no set counts as unchanged.
- **Another `4xx` doesn't set it.** The relay calls that a bug, and would answer the same each
  time the app came to the front.
- It wasn't saved, because a launch always sends. An iOS background launch doesn't, so it's
  saved since #125 (`81-relay-records.md`).

## Tests

- `SlowRelayTests`, named after the finding ids. The app-level ones build an `AppEnvironment`
  with `makePush`, which gives it a registrar with a stubbed relay but leaves out APNs, the
  badge and delivered notifications: those belong to the app installed on the machine.
- The background refresh one takes 10 s, because it waits out the real limit.
- `BackgroundRefreshTests` covers a step with a limit.
- `PushRegistrarTests`, "Old relays (#85)", has the new order.
