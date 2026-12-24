# Moving relays, and ntfy.sh in any spelling (#85)

The third security audit found three ways a relay could keep, or newly get, more than
Principle 1 allows. All three were confirmed against the code before fixing.

**Changed by #102** (`63-slow-relay.md`): the new relay's `PUT` now goes before the old
relay's `DELETE`, `DELETE`s run beside registrations instead of inside `pass`, and each one
names the token that relay was sent. The text below is updated where it differed.

**Changed by #125** (`81-relay-records.md`): `pendingUnregisters` and the tokens sent are now one saved
record per relay. The rules below still hold, except where they say so.

## The old relay forgets the device (X-068b3e2c25, X-8b8de2daa5)

`docs/notes/11-push.md` promised that changing the relay URL sends `DELETE` to the old
relay first, then `PUT` to the new one. That broke in three cases:

1. **No token yet.** `relayURLDidChange` skipped the `DELETE` when APNs hadn't given a
   token this launch, and kept no record of the old URL.
2. **A failed `DELETE`.** It was sent with `try?`, so a `429`, `5xx`, `over_capacity` or
   transport error was dropped and never retried.
3. **A `PUT` already under way.** A pass captures its URL and client once. If it was
   sleeping before a retry (5/30/120 s, or `Retry-After` up to 300 s) when the reader moved,
   the `DELETE` went out, then the pass woke and `PUT` to the old relay again, which reset
   its 60-day expiry, and nothing ever told it to forget the device after that.

### What changed

- **The `DELETE` is queued, not sent from `relayURLDidChange`.** `PushRegistrar` keeps
  `pendingUnregisters`, a list of `{url, token, since}` (`token` since #102) saved as JSON under
  `ca.pickysysadmin.Pondping.push.pendingUnregisters` in the app's settings store. It's
  only ever the app's own relay URLs, kept on the device.
- **It goes out after a pass's `PUT`** (before it, until #102), in a task of its own. It
  never overlaps a `PUT` to the same relay. A pass with no token sends nothing; the token's
  arrival (`didRegister`) forces a pass that sends it.
- **Kept until a 2xx.** The relay answers `204` for an unknown token too (its
  `docs/API.md`), so a 2xx always means done. On a retryable error (`429`, `5xx`,
  transport) the entry waits `unregisterRetryDelay` (15 minutes, saved since #125) before a store
  change sends it again, so a dead relay doesn't get a request per arriving message. On
  `over_capacity` it waits for `Retry-After`, as registrations do (#37). A launch, the
  token's arrival, and `retryIfDue` when the app comes to the front or background refresh
  runs all try again once the wait is over.
- **Dropped when it can't help.** Another `4xx` means the relay calls the request a bug, so
  it won't take it later either. An entry older than the relay's 60-day expiry is dropped
  without a request, since the relay has forgotten the device by itself (since #125, once it
  still looks so a day later). At most 8 are kept, oldest dropped first.
- **Moving back never deletes the relay in use.** Its entries were removed from the list, and
  their tokens with them, so another move away sent no `DELETE`. Since #125 it keeps them.
- **A pass stops when the URL moves under it.** Before each attempt, `pass` returns if
  `relayURL()` no longer equals the URL it started with. `relayURLDidChange` has already
  set `needsAnotherPass`, so the next pass sends the `PUT` to the new relay, and the
  `DELETE` follows.
- **A `PUT` accepted after the move is followed by a `DELETE`.** If the move lands while a
  `PUT` is on the wire, the old relay holds the device again, so its `DELETE` is held back
  until that `PUT` ends, and another pass runs. `accepted` isn't set for the old URL.
- `retryIfDue` sends a due `DELETE`, and still returns `false`: a
  `DELETE` isn't a registration, so `keepFresh` still checks whether one is stale.

### What's still out of reach

- **A rotated APNs token, at the relay in use.** It holds the old token until APNs reports
  it dead or the 60-day expiry. An old relay's `DELETE` names the token it was given, since
  #102.
- **A hostile old relay** can ignore the `DELETE`. The audit rated these low for that
  reason: the fix keeps the promise to an honest relay; it doesn't add access control.
- The `over_capacity` refusal of a `DELETE` is the relay's choice (Pondping-Relay
  `src/core/registrations.ts`, `src/core/write-budget.ts`); the client can only wait.

## ntfy.sh in any spelling (F-60e4618721)

`isNtfySH` compared the stored address with `https://ntfy.sh` exactly, and the add-server
check did the same. `NtfyServerURL` keeps a port and a trailing dot as written, and
`NtfyLink` keeps an `https` port, so `https://ntfy.sh:443` or `ntfy.sh.` was treated as a
self-hosted server: `usesRelay` was set and `RelayTargets` sent its topics' hashes to the
relay, against I26.

- `NtfyServerURL.isNtfySH` now matches the **host** `ntfy.sh` after dropping a trailing
  dot, on any scheme or port. The audit suggested `hasSameOrigin`, but that still lets
  `http://ntfy.sh` or `ntfy.sh:8443` through. ntfy.sh never forwards to the relay on any of
  them, so their hashes could only tell the relay which topics the device follows.
- `NtfyServer.isNtfySH`, `SubscriptionManager.testConnection` and the UI-test fixture all
  use it.
- **No migration.** A server already added in another spelling still has
  `usesRelay = true` stored, but `RelayTargets`, the sidebar's no-instant-push label and
  the push check all ask `isNtfySH` too, so the next registration leaves its hashes out.

## Tests

Named after the finding ids, in `PushRegistrarTests` ("Old relays (#85)"),
`NtfyServerTests`, `RelayTargetsTests` and `SubscriptionManagerTests`.

- The relay-move tests drive the stub relay: a failed `DELETE` kept across a relaunch and
  not resent by a store change inside the delay; resent by `retryIfDue` once due; queued
  with no token and sent when it comes; moving back; the 60-day and `4xx` drops; a `PUT`
  whose retry sleep moves the URL (through the injected `sleep`); a `PUT` the old relay
  answers just as the URL moves (the stub's handler flips the URL).
- `RelayTargetsTests` "ntfy.sh spelled with :443 or a trailing dot isn't registered" is
  tagged `// THREAT-MODEL I26`. It was checked against the old exact match and fails there.
