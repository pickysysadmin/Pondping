# Numbers from the network that crashed the app (#46)

The first security audit (2026-12-15, at `274c33e`) found two values that a server or the
relay controls and that reached a trapping Swift conversion. Both crashed the whole app,
not only the sync of the server that sent them, and both came back at every launch or
foreground. The audit reported the relay one twice (F-090cf8c398 and F-6e2248da43).

## The `open` event's time (X-41f8b4cc49)

A stream starts with `since=none`. When its `open` event arrives, `NtfySubscription` keeps
the event's server time as the marker, so a reconnect asks for `since=<that time>`.
`NtfyMessage` decodes `time` as any `Int64` and stores it as a `Double`-based `Date`, which
rounds anything above 2^63 − 512 up to 2^63. Building `since=` then ran
`Int64(date.timeIntervalSince1970)`, which traps on 2^63.

**Fix:** `Date.wholeUnixSeconds` (in `NtfyClient.swift`) rounds down and clamps to
`Int64`'s range, with NaN as 0. `NtfySince.queryValue` and `NtfyMessage`'s and
`NtfyAttachment`'s `encode(to:)` use it. A nonsense time now becomes a nonsense `since=`
for that server alone, which is something a server can already do to its own topics.

**Not done:** rejecting an `open` time far from the device clock, which the audit also
suggested. It isn't needed for the crash, and every fallback has a cost. Keeping `.none`
loses what arrived during the gap, and the device clock is wrong for a server whose clock
is skewed. The server's time stays the server's business.

## The relay's `Retry-After` (F-090cf8c398, F-6e2248da43)

`RelayClient` parsed `Retry-After` with `TimeInterval.init`, which reads `nan`, `inf` and
`-1e30`. On a 429, `PushRegistrar` waited `.seconds(min(retryAfter, 300))`. `min(.nan, 300)`
is NaN, a huge negative isn't clamped, and `Duration.seconds(Double)` traps on both.
`didRegister` sends with `force: true` at every launch, so one bad relay answer crashed
every install that used that relay, at every launch.

**Fix, in two places on purpose:**

- `RelayClient.retryAfter(_:)` keeps the header only if it's a finite number of zero or
  more. This covers the `503 over_capacity` path too (`capacityRetryDate` already
  dropped negatives and capped at a day; an infinite value now falls back to 00:00 UTC
  instead of a day).
- `PushRegistrar.rateLimitDelay(retryAfter:atLeast:)` checks again where the value becomes
  a `Duration`: finite and above zero, capped at five minutes, never shorter than the
  usual retry delay. The check sits next to the conversion so a later caller that builds
  a `RelayError.rateLimited` by hand can't bring the trap back.

An HTTP-date `Retry-After` is ignored, as it was before. The relay sends seconds.

## The sweep

The other numbers from the network were checked and don't trap:

- `time`, `expires` and attachment `expires` decode as `Int64` and become a `Date` through
  `TimeInterval(_:)`, which can't trap. Only writing them back to an integer could, and
  that now goes through `wholeUnixSeconds`.
- `priority` is clamped by `effectivePriority` and by `min`/`max` before any use.
- Attachment `size` is only compared and formatted.
- The critical alert `volume` was already checked for NaN and range (#15).

#54 makes this a standing rule and #55 adds a hostile-server test suite; both point at
the helpers above.

## Tests

Named after the findings: `NtfySubscriptionTests` (an `open` time of `Int64.max`, then the
reconnect), `NtfyClientTests.sinceValues` (out-of-range and NaN times), and
`PushRegistrarTests` (a 429 with `nan`, `inf`, `-1e30` and others is retried and
registers; `RelayClient.retryAfter`; `rateLimitDelay`).
