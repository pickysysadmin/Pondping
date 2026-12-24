# The server-reported `base_url` (#49)

The first security audit (2026-12-15) found four ways the `base_url` from a server's
`/v1/config` was trusted: F-e7743a9e61, F-00248ae3c6, F-3cda03bf8d and F-d029f96f54. It was
stored as any non-empty string, then used as the server's own origin:

- **Credentials.** An attachment URL on that origin counted as `.server`, so the reader's
  Basic or token credentials went with it, in the app's sweep and in the extension, with no
  tap. A `base_url` naming another host, or `http` for a server added as `https`, sent them
  there.
- **Automatic downloads.** Files on that origin downloaded without a tap.
- **The push hash.** `hashBaseURL` preferred it. A server reporting another server's address
  produced the same hash for a topic name the reader follows on both, and `RelayTargets`
  keeps only the first subscription per hash, so the other server's pushes polled this one.

## The rule

A reported `base_url` counts only when it is a well-formed server address
(`NtfyServerURL`: `http` or `https`, a host, no user info, path, query or fragment), **with
its scheme written out**, and has the **same scheme, host and port** as the address the
reader added. Default ports are filled in and a trailing dot and case are ignored, the same
comparison `AttachmentOrigin` makes (`WebOrigin` since #121, `78-web-origin.md`). Anything else is ignored and the added address is used
for everything. `NtfyServer.acceptedBaseURL(_:addedAs:)` is the one place that decides.

What's left is the case the field exists for: the server's `base-url` is the same origin
spelled differently, such as `https://host:443` when the reader typed `host`. ntfy hashes its
setting verbatim, so the reported spelling is still what the hash uses.

**No `http`→`https` upgrade.** The audit allowed one at most. It isn't needed for any real
case (stock ntfy reports nothing), and `http://host` and `https://host` can be two different
servers, so an upgrade would let one claim the other's hash. Strict is simpler to reason
about.

**The reader who added a server by IP address** while its `base-url` is a domain name was the
old example of `base_url` winning. That no longer routes push by the reported domain; the
add-server sheet now says the reported address is ignored and to add the server at the
address `base-url` gives. Stock ntfy never reports `base_url` (`05-sync.md`), so no real
server changes behaviour.

## Where it's checked

- **When stored.** `ConnectionCheck.acceptedBaseURL` is what `addServer` saves. The raw
  `reportedBaseURL` stays on the check only for the sheet's warning.
- **When read.** `NtfyServer.hashBaseURL` and `ServerSnapshot.serverAddresses` (which both
  attachment paths now use) check again, so a row stored before #49 is held to the same
  rule without a migration.

Credentials still follow `AttachmentOrigin == .server`. With the rule above, a URL can only
be `.server` by matching the added address's own origin, so credentials can't go anywhere
else. A separate "credentials only for `server.baseURL`" check would add nothing.

## Existing relay registrations

Unchanged for every real server. The hash only changes for a stored `reportedBaseURL` on
another origin, which stock ntfy can't produce. Such a row now hashes the added address, which
is what the server will route on if its `base-url` matches the address the reader added.

## The add-server sheet

| Reported | Sheet says |
|---|---|
| nothing (stock ntfy) | the address must match `base-url` exactly |
| same origin, same spelling | nothing |
| same origin, other spelling | Pondping uses that address for push |
| another scheme, host or port, or malformed | the address is ignored; add the server at `base-url`'s address |

## Tests

- `NtfyServerTests`: which reported values are accepted, and that a foreign one doesn't move
  the hash.
- `SubscriptionManagerTests.f_3cda03bf8d_…`: a foreign value isn't stored and the sheet says
  so; a same-origin spelling is kept for the hash.
- `AttachmentDownloaderTests.f_e7743a9e61_…`: a stored foreign value (as a pre-#49 row) doesn't
  make its files automatic or send credentials; a same-origin spelling still counts.
- `PushAttachmentLoaderTests.f_00248ae3c6_…`: the same in the extension.
- `RelayTargetsTests.f_d029f96f54_…`: a server reporting another's address keeps its own hash.
- `SubscriptionStoreTests.reportedBaseURL`: a pre-#49 row read back is checked again.
