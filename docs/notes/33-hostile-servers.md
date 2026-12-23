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
| A body kept in memory | `URLSession.boundedData(for:limit:overflow:deadline:checkResponse:)` (`Networking/BoundedRead.swift`) | `27-response-size-limits.md` |
| How long a server may take | `boundedData`'s required wall-clock `deadline`, and `withDeadline` (`Networking/Deadline.swift`) for each step of work; a request to a stored server runs in its lane, `ServerLanes.run` (`72-server-lanes.md`); idle timeouts never fire on a trickle | `47-slow-servers.md` |
| A number that becomes an integer or a `Duration` | `FixedWidthInteger(clampingFloor:)` and `BinaryFloatingPoint.finiteClamped(to:)` (`Networking/NetworkNumbers.swift`), `Date.wholeUnixSeconds`, or a check of its own right next to the conversion | `26-network-numbers.md` |
| Any redirect: every request to a server or the relay (#69), and anything with credentials or that the reader confirmed | `SameOriginRedirect` (`Networking/SameOriginRedirect.swift`); `boundedData` applies it by default | `30-redirects.md` |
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
suite (#55, below), not by the grep. Neither can it tell a local `URL` from a remote one, which
is why the bundle reads need a marker.

## The hostile-server suite (#55)

`PondpingTests/HostileServerTests.swift` plays a server, relay or publisher that sends
something abusive and checks that Pondping doesn't crash, hang, run out of memory or send
credentials somewhere it shouldn't. Many cases were already pinned next to the fix that
made them, by the session that made it, so the suite holds only what had no test and what
only makes sense end to end, and its `MARK` comments point at the rest. It runs in under
0.1 s: bodies arrive in chunks from the stub, and a limit that can be lowered is tested low.

| Case | Pinned by |
|---|---|
| Poll past 16 MiB (cut at its last line), single message (256 KiB since #105, throw), `/v1/config`, publish (1 MiB, throw), clear, delete, `/v1/account` (64 KiB, succeed) | `NtfyClientTests` `f_fece639150_*`, `x_539e099878_*` |
| `http` action answering 4 MB: reads 64 KiB, shows the status | `HostileServerTests` `f_8d2fa7f753_actionHugeBody`; session limits in `MessageTextTests` |
| Download size cap while reading, tap limit, 1 GB ceiling, 30-minute timeout | `AttachmentFetcherTests`, `AttachmentPolicyTests` `f_e6931625cc_*` |
| Stream line past its cap | `HostileServerTests` `streamLineCap` |
| Stream lines arriving faster than sync stores them: at most 64 held, then a reconnect from the last message taken; sweep requests and Darwin signals that left a task each (#70, `38-floods.md`) | `HostileServerTests` `f_8460456293_streamBufferIsBounded`; `NtfySubscriptionTests` `f_8460456293_*`; `AttachmentDownloaderTests` `x_ed0ad5db3f_*`; `CoalescedReloadTests` `f_8bc93b04f3_*` |
| `Retry-After` NaN, ±inf, ±1e30, 1e300, -1, empty, blank, garbage | `PushRegistrarTests` (`F-090cf8c398 / F-6e2248da43`) |
| `open` time at `Int64.max` / `Int64.min`, then `since=` | `NtfySubscriptionTests` X-41f8b4cc49; `HostileServerTests` `x_41f8b4cc49_openTimeNearInt64Min` |
| Message `time`, `expires`, `priority`, attachment `size`/`expires` at the ends of their types, through decode, store, marker, prune, cap, day groups, formatting, attachment decision, re-encoding | `HostileServerTests` `extremeMessageNumbers` |
| Automatic download redirected off origin, with or without credentials; tap with credentials | `AttachmentFetcherTests` `f_a5c5535d99_*`, `credentialsRefuseOtherHost`; callers' flags in `AttachmentDownloaderTests`, `PushAttachmentLoaderTests` `f_3ddd8f45bc_*` |
| Confirmed `http` action redirected to a LAN host | `HostileServerTests` `f_c4924de193_actionRedirectEndToEnd` (the real send path); the rule in `MessageTextTests`, `NtfyClientTests` |
| `NtfyClient` with credentials redirected off the server (poll, message, config, stream) | `HostileServerTests` `credentialedRedirectRefused`, `credentialedStreamRedirectRefused`, `redirectsStillFollowed` |
| `NtfyClient` without credentials redirected off the server, the NSE's poll-by-ID included; the `http` → `https` upgrade still followed (#69) | `HostileServerTests` `f_6232a3b47f_*` |
| Relay registration PUT or DELETE redirected to a LAN host; `boundedData`'s default rule (#69) | `HostileServerTests` `x_2a4bfee8b0_*` |
| `/v1/config` reporting another host, scheme or port | `HostileServerTests` `f_3cda03bf8d_reportedBaseURLEndToEnd`; `NtfyServerTests`, `SubscriptionManagerTests` `f_3cda03bf8d_*` |

**What the suite changed.**

- **`NtfyClient` refuses a redirect off the added origin when it carries credentials.**
  #50 left it on URLSession's default (follow anywhere). Checked on macOS 27 against two
  loopback ports, the system drops `Authorization` on a cross-origin redirect for 301, 302,
  303, 307 and 308, so nothing leaked, but the other host's answer was still read as the
  server's messages, and the safety rested on system behaviour nothing pinned. Now the house
  rule applies: `boundedData(followsRedirect:)` for every read and `SameOriginRedirectPolicy`
  for the stream. A refusal is `httpFailure(3xx)`, which isn't retried. Without credentials
  redirects were still followed, so an `http` address a server upgrades to `https` worked.
  **Changed in #69:** without credentials only that upgrade is followed off the origin; see
  `30-redirects.md`.
  The stub copies every header onto a redirected request, so a test can't show what the
  system strips; the tests check that the redirect isn't followed at all.
- **`MessageDetailView.sendHTTPAction(_:session:)`** holds the `http` action's send, out of
  the view with the session injectable, so the tests drive the real path.
- **`NtfyClient.lineLimit`** is the stream's line cap, `maxLineBytes` (1 MiB) by default.
  The stream reads a byte at a time, about 12 µs a byte in Debug, so the test proves the cap
  at 4 KiB rather than spend over ten seconds on 1 MiB.
- **A malformed attachment keeps its message.** An attachment `size` of `1e300` drops the
  attachment (it decodes with `try?`) and keeps the message; a `time` no `Int64` holds drops
  that one line. Both are pinned in `extremeMessageNumbers`.

## Tests

`NetworkNumbersTests` covers NaN, ±infinity, ±1e300, 2^63, the largest double below it,
narrow and unsigned integers, and that every value `finiteClamped` lets through makes a
`Duration`. The existing `NtfyClientTests.sinceValues` and `PushRegistrarTests` cover the
two callers that moved onto the helpers.
