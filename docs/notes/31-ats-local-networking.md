# What `NSAllowsLocalNetworking` lets through (#51)

The first security audit (2026-12-15) raised F-810b57c461. Apple's documentation says the key
lets ATS "connect to unqualified domains, `.local` domains, and IP addresses using IPv4 or
IPv6", and `05-sync.md` repeated that. Read literally, any IP literal could take plain
`http`, public ones included. A reader who added `http://<public IP>` would then send their
Basic or token credentials and every message across the internet in cleartext, while the Add
Server footer told them `http` "works only on your local network". The finding depended on
that reading and asked for it to be settled before any code changed.

## The answer: ATS checks the address range

It was settled on 2026-12-16 by loading plain `http` URLs from inside the app host, so
Pondping's own Info.plist applied, on macOS 27.3 and on the iOS 27 simulator. Both gave the
same results. A refused load fails at once with -1022
(`appTransportSecurityRequiresSecureConnection`). Anything else means ATS let the request
through and the network then failed.

| Target | Result | ATS |
|---|---|---|
| `203.0.113.5`, `198.51.100.5` (public, documentation ranges) | -1022 | **refused** |
| `[2001:db8::5]` (public IPv6, documentation range) | -1022 | **refused** |
| `100.64.255.1` (CGNAT, 100.64.0.0/10) | -1022 | **refused** |
| `10.255.255.1`, `172.16.255.1`, `192.168.255.254` (RFC 1918) | timeout | allowed |
| `169.254.255.1` (link-local) | timeout | allowed |
| `[fd00::5]` (ULA), `[fe80::5]` (link-local) | -1009, no IPv6 route | allowed |
| `127.0.0.1`, `[::1]` (port 9) | -1004, refused by the port | allowed |
| `ntfy.invalid` (dotted public name) | -1022 | **refused** |
| `ntfyprobe` (bare name), `ntfyprobe.local` | DNS failure, timeout | allowed |

So the finding doesn't hold on OS 27, the only OS Pondping supports. Plain `http` reaches
only private, link-local and loopback addresses, bare names and `.local` names. The footer's
promise is true, and no app-level check was added: a check in `NtfyServerURL` would repeat
what ATS already enforces, and would have to track the same ranges.

## The regression test

`AppTransportSecurityTests` (F-810b57c461) loads public IPv4 and IPv6 literals and a public
hostname, and expects -1022. It also loads loopback and expects ATS to let the request through
(-1004 from the port). It uses a real `URLSession` in the app host, not the stub, because
the behaviour under test is the system's. Every target fails fast, and the public literals
are unrouted documentation ranges, so a run sends nothing off the machine.

If the test ever fails, because Apple widens the exemption or someone replaces
`NSAllowsLocalNetworking` with `NSAllowsArbitraryLoads`, the audit's fix becomes necessary.
Adding `NSAllowsArbitraryLoads` alongside it does nothing: the system ignores it while
`NSAllowsLocalNetworking` is present, and the tests still passed when it was added (#45). That fix would be to refuse
`http://` to a non-private IP literal in `NtfyServerURL.init` or Add Server, or at least warn
before credentials are saved for one.

## A consequence for Tailscale users

Tailscale gives devices addresses in 100.64.0.0/10, and ATS refuses those over `http`. A
MagicDNS name with dots (`host.tailnet.ts.net`) is refused too, because it's a qualified
public-looking name. The bare MagicDNS name (`http://host`) works, as do Tailscale's own
HTTPS certificates. Nothing was changed for this, since an ATS exception for a CIDR range in
`NSExceptionDomains` (iOS 17 and later) would widen what the app allows. It's recorded here in
case a reader asks.
