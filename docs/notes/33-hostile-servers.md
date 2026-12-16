# The server may be hostile (#54)

Nearly every client finding in the first security audit (2026-12-15, #46 to #52) had one
root cause: Pondping trusted what a server or the relay sent. It read bodies with no size
limit (#48), converted numbers that trap on NaN or out-of-range values (#46), followed
redirects anywhere (#50), and believed the reported `base_url` (#49). That was fine while
every server was Eric's own. Once strangers point the app at servers they run, or ones they
don't control, every value from the network has to be treated as hostile. This note turns
those four fixes into one standing rule. CLAUDE.md (**Code style**) carries the short form,
and `THREAT-MODEL.md` carries it as G4.

## The rule

Every value from the network (an ntfy server, the relay, a publisher's message or action
URL, an attachment host, HTTP headers) goes through:

| Kind | Use | Note |
|---|---|---|
| A body kept in memory | `URLSession.boundedData(for:limit:overflow:checkResponse:)` (`Networking/BoundedRead.swift`) | `27-response-size-limits.md` |
| A number that becomes an integer or a `Duration` | `FixedWidthInteger(clampingFloor:)` and `BinaryFloatingPoint.finiteClamped(to:)` (`Networking/NetworkNumbers.swift`), `Date.wholeUnixSeconds`, or a check of its own right next to the conversion | `26-network-numbers.md` |
| A request with credentials, or one the reader confirmed | `SameOriginRedirect` (`Networking/SameOriginRedirect.swift`) | `30-redirects.md` |
| Anything that decides where credentials go, what downloads without a tap, or the push hash | the added address's origin; a reported `base_url` only through `NtfyServer.acceptedBaseURL` | `29-reported-base-url.md` |

Never use a bare `URLSession.data(for:)`, `.data(from:)` or `.bytes(for:)` collected with
no limit, and never `Data(contentsOf:)` on a URL that might be remote. On a network value,
never use a bare `Int(x)`, `Int64(x)` or `Duration.seconds(x)`. `Date(timeIntervalSince1970:)`
from an `Int64` can't trap, but turning that date back into an integer can, so use
`wholeUnixSeconds`.

**Clamp or drop?** Clamp when the value still means something at the edge: a time at
`Int64.max` is still "very late", and a `Retry-After` of a week still means "wait the
longest". Drop when it doesn't: NaN and infinity are never what a server meant, only what a
parser accepted (`TimeInterval("nan")` parses), so `finiteClamped` returns nil for them and
the caller falls back to its own default. Integer arithmetic on a network value traps on
overflow too, so check before adding: `AttachmentPolicy.tapLimit` refuses a size of 1 GB or
more before it adds 10%.

## The general number helpers

#46 fixed its two crashes with helpers made for each case. There was nothing general for
the next one, so #54 added `NetworkNumbers.swift` (the app and the extension both compile
it):

- `Int64(clampingFloor: x)`, and the same for any fixed-width integer, rounds down and
  clamps, with NaN as 0. It compares against the bound converted to the floating type, so
  `Double(Int64.max)`, which is 2^63, lands on `.max` instead of trapping. `wholeUnixSeconds`
  is now a call to it.
- `x.finiteClamped(to: range)` returns nil for NaN and infinity and clamps everything else.
  `PushRegistrar.rateLimitDelay` uses it where `Retry-After` becomes a `Duration`.

`RelayClient.retryAfter` and `CriticalAlerts.volume` keep their own checks. They drop a
negative value or play a bad volume at full, which is a different answer than clamping.

## The sweep

Searched `Pondping/` and `PondpingNotificationService/` after #46 and #48 for URLSession
reads, `contentsOf:` reads, integer and `Duration` conversions, `timeIntervalSince1970`,
header reads, and arithmetic on decoded fields. Nothing new turned up:

- **Reads.** Only the three expected unbuffered reads remain: `boundedData` itself
  (`dataTask(with:)`), the stream (`bytes(for:)`, 1 MiB a line), and `AttachmentFetcher`
  (`bytes(for:delegate:)`, streamed to disk under `maxBytes`). The two `Data(contentsOf:)`
  calls read files in the app bundle (the emoji table and the provisioning profile).
- **Numbers.** `NtfyMessage` `time`/`expires` and attachment `expires` decode as `Int64` and
  go through `TimeInterval(_:)`; `priority` is clamped wherever it's used; attachment `size`
  is only compared and formatted, and `tapLimit` checks it before adding; `volume` is range-
  checked; `Retry-After` is checked twice. `/v1/config` carries no numbers Pondping reads.
  The APNs payload's `hash` and `poll_id` are strings. Content-Length is only compared.

## Keeping it enforced

`scripts/check-network-rules.sh` is a grep, run by `scripts/run-tests.sh` before every unit
run (and `all`), so a break fails in a second instead of after a simulator boots. It fails
on any line in `Pondping/` or `PondpingNotificationService/` with:

- a URLSession read: `.data(for:`/`(from:`, `.bytes(...)`, `.download(...)`, `.upload(for:`,
  `dataTask(`, `downloadTask(`, `uploadTask(`, `webSocketTask(`, `streamTask(`;
- `Data(contentsOf:` or `String(contentsOf:`;
- `.seconds(` or `.milliseconds(` with anything but a number literal, since `Duration`'s
  floating-point initializers trap.

A line that has a reason carries `// network-rule: <why it's safe>` on the same line or the
line above; the reason is required. Six lines carry one today: the three reads above, the
two bundle files, and `rateLimitDelay`'s `.seconds`. Comment lines and the test targets
aren't checked.

**Why a grep and not a unit test.** A Swift Testing test would have to read the source
tree. That works from the iOS simulator, but the macOS unit tests run inside the
sandboxed app, which can't read `~/Documents`. A script in `run-tests.sh` runs everywhere
and needs nothing new.

**What it can't see.** A bare `Int(x)` on a network `Double` looks like every other
`Int(x)`, so integer conversions are held to the rule by review and by the hostile-server
tests in #55, not by the grep. Neither can it tell a local `URL` from a remote one, which
is why the bundle reads need a marker.

## Tests

`NetworkNumbersTests` covers NaN, ±infinity, ±1e300, 2^63, the largest double below it,
narrow and unsigned integers, and that every value `finiteClamped` lets through makes a
`Duration`. The existing `NtfyClientTests.sinceValues` and `PushRegistrarTests` cover the
two callers that moved onto the helpers.
