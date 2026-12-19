# What requests carry beyond the request: action cookies and relay language (#73)

Written 2026-12-18, from the second security audit's findings F-6c76d1bf6d and
X-bbb6344baa. Both were checked against the code before fixing and held.

## Action cookies (F-6c76d1bf6d)

`MessageDetailView.actionSession` sends every confirmed `http` action. It was
`URLSessionConfiguration.ephemeral` and nothing more, and its comment said it shared no
cookies. An ephemeral configuration still has an in-memory cookie store and cache that
last as long as the session, and this session is a static that lasts as long as the app.
A publisher who picks an action's host and answers with `Set-Cookie` got that cookie back
with every later action to the host, from any message or topic, until the app quit: one
device's actions linked together, which I19's "nothing beyond the request itself" rules
out.

**The fix sets `httpCookieStorage = nil`, `httpShouldSetCookies = false` and
`urlCache = nil`**, as the relay session already did (I27). The relay session also gets
`httpShouldSetCookies = false` now, so the two read the same. A fresh session per action
would also have worked, but a session that can't store anything says so in one place and
is what the test pins.

## The relay's Accept-Language (X-bbb6344baa)

`RelayClient.send` set `Content-Type` and `User-Agent` only. CFNetwork adds its own
`Accept-Language`, the device's preferred languages and region, to a request without
one (N9 records it for actions). So every registration told the relay that too, although
I26 and A3 say `User-Agent` is the only header that says anything about the device.

**The fix sets `Accept-Language: *` on every relay request** (`RelayClient.acceptLanguage`).
CFNetwork only adds the header when the request has none. `*` is the same on every
device and asks for nothing; the relay reads no language. Removing the header isn't
possible from URLSession, so an explicit constant is the way to keep the OS value out.

- **What's left.** CFNetwork still adds `Accept` and `Accept-Encoding`. Both are the
  same on every device with the same OS, which the `User-Agent` already narrows to, so
  they add nothing I26 cares about. Not changed.
- **Actions keep the system's `Accept-Language`.** N9 accepts it there: the reader
  tapped, and the request goes to the host the confirmation showed.
- **The test's limit.** `StubURLProtocol` sees a request before CFNetwork adds its
  defaults (it saw no `Accept-Language` at all with the fix removed), so the test pins
  that the request sets `*` and carries no header beyond `Content-Type`, `Content-Length`,
  `User-Agent` and `Accept-Language`. That the explicit value stops CFNetwork's is the
  documented behaviour, not something the stub can show.

## Tests

- `MessageTextTests.f_6c76d1bf6d_actionSessionKeepsNoCookies` (I19).
- `PushRegistrarTests.x_bbb6344baa_noDeviceLanguage` (I26). Checked to fail with the
  header line removed.
- `PushRegistrarTests.relaySessionKeepsNothing` also checks `httpShouldSetCookies` (I27).

`THREAT-MODEL.md` was not changed: both fixes make the code keep promises it already made.
