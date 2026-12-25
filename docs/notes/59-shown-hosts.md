# Hosts and other people's text on screen (#98)

Written 2026-12-22. The fourth audit's findings about addresses and text from links, servers,
publishers and the relay.

`boundedName` is now `ForeignName` (#115, `73-foreign-names.md`), and the host rule is `WebOrigin.shown` (#121,
#122).
`NtfyServerURL.displayName` follows it too since #118. Since #121 `WebOrigin` does the check on a server
address's host and shows where a link goes (`78-web-origin.md`).

## Escaped hosts in a server address

The audit expected `https://ntfy%2Esh` to be stored as written, so `isNtfySH` would miss it and
its topic hashes would go to the relay (F-ef96530ca4, F-60e4618721), and expected an escaped
newline or bidi override to reach the screen (X-486c11c426).

**On OS 27 most of that didn't hold.** Setting `URLComponents.percentEncodedHost`, which
`NtfyServerURL.init` already did, decodes and normalises the host: `ntfy%2Esh` came out as
`ntfy.sh`, and a host that decodes to a newline, an override or a space left no `string`, so it
was refused. What did get through was an **IPv6 zone**: `[::1%25%0A…]` kept its escapes and
`displayName` decoded them.

The setter's behaviour isn't documented, so `NtfyServerURL.init` now checks its result: no `%`
may be left in the host, except the `%25` before a zone made of `a-z`, `0-9`, `-`, `.` and `_`. Since #137 only a link-local
address may have one, of at most 15 characters (`78-web-origin.md`).

**Why not refuse any `%` in `percentEncodedHost`**, as the audit suggested: that property escapes
every international name, `xn--bcher-kva.example` included, so those servers couldn't be added.
The check reads `encodedHost`, which gives the `xn--` form.

## What's shown

- **An external attachment's host** (X-28eae8b5fc, X-8557839191) keeps its escapes, and an
  international name is in its `xn--` form. Since #121 an escaped host never
  counts as the server's.
- **An aged-out external attachment** (F-1e24cda169) names its host and no longer says the server
  has it. Every state with a Download button now names an external host.
- **A reported `base_url`** (F-959b5fae68) is quoted in Add Server only when it parses as a server
  address, normalised and through `boundedName`. Otherwise the sheet says the server reports an
  address that isn't the one added.
- **A refused link's topic or scheme** (F-4a91a1f4bb) goes through `boundedName`.
- **The relay's `error`** (X-18a55dc14a) is kept only when it matches `[a-z0-9_]{1,40}`, the shape
  of its codes. Otherwise only the status is shown.

## A padded `base_url` (X-2925c00a0b)

`acceptedBaseURL` returned the value untrimmed, so 1 MiB of spaces was stored and hashed for every
topic. It now returns the trimmed value and refuses anything over 2,048 bytes, and so does decoding
`/v1/config`. Checking in `acceptedBaseURL` covers rows already stored, with no migration.

## Tests

Named after the finding ids, in `NtfyServerTests`, `NtfyLinkTests`, `SubscriptionManagerTests`,
`AttachmentPolicyTests`, `AttachmentStatusTextTests` and `PushRegistrarTests`. The escaped ntfy.sh
test passes without this change too: it pins what the setter does.

G5 in `THREAT-MODEL.md` states the rules for the attachment host, the reported `base_url` and the
relay's error (approved by Eric), and their tests carry its tag.
