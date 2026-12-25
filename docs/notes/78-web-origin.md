# One type for a web origin (#121)

Written 2026-12-23, from the fifth security audit. Every audit had found another spelling that one
comparison missed. "Same server" was worked out in three places, from `URL` parts where nil means both
"absent" and "couldn't be read".

## What the system does

Tested on macOS 27.3 with real listeners and URLSession:

| Address | `URL.port` | Connects to |
|---|---|---|
| `:99999999999999999999` | nil | **65535**, with `Authorization` |
| `:80000`, `:83616` | as written | the number modulo 65536 (14464, 18080) |
| `:0`, `:65536` | as written | nothing |
| `host:/` | nil, and no `rangeOfPort` | the default port, as RFC 3986 says |
| `:0…018080` | 18080 | 18080 |
| `host..` | | doesn't resolve |

**Redirects, a correction to the issue.** In a real redirect, URLSession's request gives `port` as
2147483647 for the first row, not nil, so the old rule already refused it. It was wrong for a URL the app
parsed itself: a redirect *from* such an address to the default port was followed, as a confirmed `http`
action's could be. URLSession also drops `Authorization` on every redirect, on the same origin too. Both
directions are refused now, without relying on either.

## The type

`WebOrigin` (`Networking/WebOrigin.swift`) has a scheme, a host and a port, and no value at all unless each
is clear: `http` or `https`; a host of at most 253 characters with no empty label and no escape but an IPv6
zone's; a port from 1 to 65535, or none.

- **It isn't `Equatable`.** `WebOrigin(a) == WebOrigin(b)` would call two unreadable addresses the same,
  because nil equals nil. That doesn't compile. `isSame(as:)` is false for nil.
- **Everything compares through it**: attachments, redirects, a reported `base_url`, ntfy.sh and Add
  Server's sign-in rule. `scripts/check-origin-rules.sh` fails on a port read, or a host compared, in any
  other file, without an `// origin-rule: <why>`.
- **A host in brackets is parsed** (#137, below).
- **An escaped host is never the server's.** `https://n%74fy.example.com/file/x` used to match, and now
  waits for a tap. ntfy doesn't write such URLs. `NtfyServerURL` still accepts one typed as an address,
  because it normalises the host first.
- **Two spellings of an IPv6 address differ** (`[0:0::1]` and `[::1]`), as before.

## IPv6 addresses and zones (#137)

Audit 6 (F-ff82fd4c76) found that a zone could be any length on any address, and only the last 40
characters of a host were shown. `[2001:db8::bad%25aaaa….nas.example.com]` showed nothing of the real
address, in the `http` confirmation and in Add Server. URLSession ignores a made-up zone on an address that
isn't link-local, and connects.

- **A zone is accepted only on a link-local address** (`fe80::/10`, by its parsed bytes), and up to 15
  characters, the longest interface name.
- **What's in the brackets must be an IPv6 address.** Foundation takes anything there,
  `[v1.nas.example.com]` included. `inet_pton` decides.
- **At most 45 characters of address.** `inet_pton` takes any number of zeros before a group
  (`2001:000…0db8::1`), which would make an address any length again. Seen on macOS 27.3.
- **An IPv6 address is never cut**: its beginning says whose it is. The longest, with a zone, is 65
  characters with its brackets. With `http://` and a port it fits an iPhone's screen at the largest text size
  in Add Server and in the `http` confirmation, there with **Send Request** below it (iPhone 17 simulator,
  upright). On its side at that size the confirmation's beginning has to be scrolled to.
- **One that's no clear origin** has no button or server, but an attachment or a click link still names it.
  It's cut after its first 46 characters, the bracket and the longest address, so whatever follows can't
  replace the address.

A stored server with an address this refuses is treated as below.

## What stays exactly as it was

- **`NtfyServerURL.string`**, which the relay's topic hashes come from, and a reported `base_url`, hashed
  as sent. `https://host` and `https://host:443` are still two servers.
- **`originString`**, which names each alert record (`76-alert-record.md`). An international host is written
  there with escapes (`b%C3%BCcher.example`), not as `xn--…`, because that's what #119 wrote. A test holds
  the literal strings, and passes on the code from before this change.

## A server stored with an address that's now refused

A link such as `ntfy://host:80000/topic` could have stored one, if something answered on the port it wraps
to. Such a server:

- keeps its row, topics and messages, and is listed by its address as stored;
- isn't contacted, by sync, the outboxes, downloads or the extension, and its topics leave the relay;
- shows "Sync failed" with what to do. It used to go back to looking idle as soon as the streams opened;
- can be removed, and its sign-in goes too. `clear(address:)` takes the stored text, since there's no
  `NtfyServerURL` to clear by.

There's no migration, because there's no right address to guess.

## Showing where a request goes

`WebOrigin.shown` is the host with `http://` and the port when they aren't the usual ones.
`shownAddress` always has the scheme, for telling two apart. `URL.shownDestination` is the same for any
link, and falls back to the address as written when there's no origin.

**A host name over 40 characters loses its beginning, never its end** (X-fbc5a0268c). The end says whose it is,
and the sender chose the beginning. 64 was tried first: at the largest text size it pushed the end off an
iPhone's screen. An IPv6 address is shown whole instead (#137, above). This replaces the "nothing is removed" rule in `73-foreign-names.md`.

- **Add Server** has a "Connects to" line under the address field, above the sign-in: always for a link, and
  for a typed address when it's over 24 characters or doesn't say where it goes, such as an international
  name. The field is one line and shows only the beginning; seen on an iPhone simulator.
  At the largest text size iOS adds a hyphen where the host wraps (`evil.ex-ample`). That's still open: #122
  tried typesetting the line as no language (`zxx`), and the hyphen stayed.
- **Its base-url warning** shows the parsed address in both branches (F-390dbb8574). The accepted one used
  the raw text, which is only for hashing.
- **An attachment's host, the click button and a refused redirect** use `shownDestination`, so they now say
  the port and `http`.
- **The `http` confirmation** shows `WebOrigin.shown` in the app's own sheet since #122, and `URL.shownHost`
  is gone (`56-http-action-confirmation.md`).
- **A port that wraps is kept whole** by `breakingBeforePort`, for drawing only (#134,
  `16-accessibility-and-performance.md`).
- **A server's name in lists** (`displayName`) is unchanged: the reader has already added it.

## Tests

`WebOriginTests`, and tests named after the findings in the attachment, Add Server and
`SubscriptionManager` suites. `LinkTests.testALongHostInALinkShowsItsEnd` runs at the default and the largest
text size, and `testTheLongestIPv6AddressInALinkShowsWhole` (#137) at the largest. Each of #121's was run against the old code, or with its fix undone, and failed. For that UI test and the
sign-in clean-up of a refused server that's only true since #122, which ran each with only its own fix undone
(2026-12-23).
