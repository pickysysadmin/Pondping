# An http action does what its confirmation says (#95)

Audit 4 found two ways a publisher could make the confirmation for an `http`
action misleading (#95), and audit 5 found that the second was closed too
narrowly (#122). Since #122 the request is one checked value,
`HTTPActionRequest` (`Features/Messages/MessageText.swift`). The confirmation and
the send both take it, so they can't disagree. It isn't made at all when any part
is refused: **the action gets no button**, and nothing says why. A request with
some of the publisher's parts left out isn't the one they asked for.

## The method (F-4a2b291ca2, F-a90e260fd4)

The confirmation shows the method, and `URLRequest` accepts any string as one. A
method of `GET request to safe.example. Sends a` put a fake host in front of the
real one.

Only GET, HEAD, POST, PUT, PATCH, DELETE and OPTIONS are accepted, in any case,
with POST still the default.

- A list, not HTTP's own token rule: `SAFE.EXAMPLE` is a valid token.
- Not replaced by POST: that would send something the publisher didn't ask for.

## The headers (F-60ee4def90, X-6836ee2aec)

#95 dropped a header called `Host` and passed every other. **CFNetwork writes a
header's name as it's given.** Seen on macOS 27.3 with a loopback listener:

| Set on the request | On the wire |
|---|---|
| name `X: y␍␊Host: other␍␊X-Z` | a second `Host` line |
| name with a blank line | a second, whole request |
| name `Host: other, X` (only a colon) | a `Host:` line |
| name ` Host` or `␉Host` | folds into the line above |
| name `Ĥost`, `Ｈost`, `X-١` | mangled: `: x`, `X-: 2` |
| value with CR, LF or CR LF | the whole header is left out |
| value with CR LF **then a space or tab** | sent, as a folded line |
| value with NUL | sent |
| `Content-Length`, `Transfer-Encoding` | ignored |
| `Connection`, `Expect`, `Upgrade`, `TE` | sent |

So the audit's "a value holding CR LF was not sent" is only partly right.

The whole action is now refused for:

- a name that isn't an HTTP token (RFC 9110, 5.6.2): empty, a space or tab
  anywhere, a colon, a control character, anything not ASCII;
- two names that differ only in case. `URLRequest` keeps one, and which depends
  on the dictionary's order;
- a control byte other than a tab in a value: CR, LF and NUL since #122, the
  rest and DEL since #130 (below). Looked for in the bytes, because Swift reads
  CR LF as one character that equals neither;
- `Host`, `Content-Length`, `Transfer-Encoding` or `Connection`. A publisher who
  set `Connection: close` loses the button. `Host` used to be dropped and the
  rest sent; #122 reverses that;
- `Keep-Alive` or `Proxy-Connection`, which HTTP/2 leaves out (#133, below);
- a method override header (#129, below);
- a header that replaces the path or the host (#138, below).

Every other header is sent, its value as UTF-8 (#130, below), the publisher's
`Authorization` and `Cookie` included.

## Method override headers (#129)

The confirmation shows the method and not the headers, and some servers and
frameworks obey a header over the method: a reader could confirm a `POST` that
the server treats as a `DELETE`. Eric decided (2026-12-23) to refuse the action,
as for `Host`, rather than show the headers: most readers can't judge them, and
they may hold a secret.

Refused: `X-HTTP-Method-Override`, `X-HTTP-Method` and `X-Method-Override`.

- **Case doesn't matter, and nor does which mark stands for a hyphen.** CGI,
  WSGI, Rack and PHP give an app `HTTP_X_HTTP_METHOD_OVERRIDE` for
  `X_HTTP_Method_Override` too, and the underscore is a legal token character,
  so it went out as written. Every mark is read as a hyphen before the name is
  compared (`asAServerMayReadIt`), which covers older gateways that mapped `.`
  and the rest the same way. It applies to the whole list, so `Content_Length`
  and `Transfer_Encoding` are refused too.
- Spaces, control characters and letters outside ASCII were already refused:
  the name isn't a token.
- An action that needs another method can give it: `PUT`, `PATCH` and `DELETE`
  are allowed, and the confirmation shows them.
- There's one path that sends an action, the detail's button and its sheet.
  Notification buttons are made for `view` actions only.

**Known names only.** A server can be set to obey any header. Some frameworks
also take the method from a `_method` field: `Rack::MethodOverride`, which Rails
uses, reads it from a `POST`'s form body, which the sheet doesn't show, before it
looks at the header. **Eric decided to leave it** (2026-12-24, #133): catching it
would mean parsing every body format, and showing the body is what was decided
against for headers. I19 says that only known header names are covered.

## Path and host override headers (#138)

The same trick for the path, which the confirmation also shows. Some servers and
proxies act on `X-Original-URL` or `X-Rewrite-URL` in place of the request line,
and on `X-Forwarded-Host` in place of `Host`. All three refuse the action, in any
case and with any mark for a hyphen, as above. Known names only, as above.

## Headers about one connection (#133)

`Connection`, `Keep-Alive`, `Proxy-Connection`, `Upgrade` and `TE` describe one
HTTP/1.1 connection, and HTTP/2 forbids them (but `TE: trailers`). Measured on
2026-12-24 on macOS 27.3 and the iOS 27.3 simulator, both identical, with a
throwaway probe outside the app: a `POST` with and without a body, to a raw
HTTP/1.1 listener, and over TLS to Node's HTTP/2 server and to a listener that
logged the undecoded HTTP/2 frames.

| Header | HTTP/1.1 | HTTP/2 |
|---|---|---|
| `Keep-Alive`, `Proxy-Connection` | sent | **left out, and the request goes without it** |
| `Upgrade` (`websocket`, `h2c`, `foo/2`) | sent | never used: CFNetwork then offers the server only HTTP/1.1, and sends the header there. A server with HTTP/2 alone fails the connection (-1200) |
| `TE: trailers`, in any case | sent | sent |
| `TE` with another value | sent | sent. A strict server rejects it (Node does), and the reader sees an error (-1005) |

So the first two refuse the action, as `Connection` does, over either protocol:
the app can't know which one a request will use. `Upgrade` and `TE` are **not
refused**, because nothing was ever sent without them. #130's probe saw them fail,
most likely because its server took only HTTP/2 and was strict.

`Keep_Alive` and `Proxy_Connection` do go out over HTTP/2. They're refused
because the whole list is matched as in #129.

Twenty-two other names were tried, `Trailer`, `Expect`, `HTTP2-Settings`, `Via` and
`Proxy-Authorization` among them, and all arrived over both protocols. HTTP/3
wasn't tried.

## Header values are UTF-8 (#130)

CFNetwork writes a header value as Latin-1 and **cuts it at the first character
that isn't**: `✅ done` went out empty, and `é` as the one byte
E9, which ntfy shows as `Caf�`. Nothing told anyone.

`HTTPActionRequest.asSent` now gives `URLRequest` each UTF-8 byte as the Latin-1
character with its number, so CFNetwork writes the bytes back out unchanged.
Only the request is encoded: `headers` and the stored action keep the
publisher's text. The check in `allows` reads `value.utf8`, which is what goes.

**Measured** on the iOS 27.3 simulator and macOS 27.3, with a throwaway probe
outside the app, over HTTP/1.1 and over TLS with HTTP/2, both identical:

| Value | Before | Now |
|---|---|---|
| `✅ done` (`e2 9c 85 20 64 6f 6e 65`) | empty | the eight bytes |
| `Café` (`43 61 66 c3 a9`) | `43 61 66 e9` | the five bytes |
| every byte 0x20 to 0x7E and 0x80 to 0xFF, at the start, middle and end | | unchanged |
| 1 MB over HTTP/1.1 | | whole |
| 100,000 bytes over HTTP/2 (64,000 passed) | | the request fails and says so; nothing is cut |

The bytes 0x80 to 0x9F, and a last byte of 85 or A0, which Latin-1 reads as a
line end or a space, aren't touched. A same-origin redirect carries the same
bytes (the system drops `Authorization` on it, `78-web-origin.md`, and the body
and `Content-Type` when it turns a `POST` into a `GET`).

**Spaces and tabs at either end of a value are left off.** Over HTTP/1.1
CFNetwork writes them, and over HTTP/2 it leaves out the whole header of a value
that has them, so there `"  done "` sent no header at all. They aren't
part of a value (RFC 9110, 5.5), ntfy trims them, and so does `fetch`.

**Control bytes other than a tab now refuse the action.** Over HTTP/2 CFNetwork
leaves out the whole header for any of 0x01 to 0x08, 0x0B, 0x0C, 0x0E to 0x1F
and 0x7F, and the request goes without it. ntfy answers 400 to them over
HTTP/1.1. The app can't know which protocol a request will use.

**What other clients do** (read in their source on 2026-12-24: ntfy `eb9d1bc`,
ntfy-android `294b76b`). None sends a character outside ASCII as UTF-8:

- **The web app** (`Notifications.jsx`, `sw.js`) hands the headers to `fetch`,
  whose values are bytes: `é` goes as E9, and a character above U+00FF throws,
  so the action fails and says so. (Fetch and Web IDL; the bytes and the trim
  seen with Node's `fetch`, not in a browser.)
- **The Android app** (`UserActionWorker.kt`) calls OkHttp's `addHeader`, which
  takes only a tab and U+0020 to U+007E, so any other value fails the action.
- **The server** (`server/util.go`, Go's header reader) keeps bytes 0x80 to 0xFF
  as they are, reads the value as UTF-8, decodes RFC 2047 words and trims it.

**What a server can notice.** One that read these headers as Latin-1, and got
`é` right from the web app or from Pondping before, now reads `Ã©`. UTF-8 is
what the publisher wrote and what ntfy reads, so there's no setting for it.

**Left to #133** (above): `Keep-Alive`, `Proxy-Connection`, `Upgrade` and `TE`
over HTTP/2.

**Diff review (2026-12-24)**, with the security-audit skill against run 5's
baseline, by the session that wrote the change: no findings. The new refusal
takes in the old one and reads the bytes that are sent. A publisher could
already send any one byte from 0x80 to 0xFF by writing the Latin-1 character,
so UTF-8 sequences give no new bytes.

## What the confirmation shows (F-0b6e4b9cc9, F-cce0d298c3)

It used to show the method and the whole host, and nothing of the scheme, port or
path, which the send kept. Now:

- the origin, as `WebOrigin.shown` gives it: `http://` and the port when they
  aren't the usual ones, and the last 40 characters of a longer host
  name, or a whole IPv6 address (#137)
  (`78-web-origin.md`). **A URL with no clear origin gets no button**, which takes
  in the escaped hosts #98 showed with their escapes;
- the path and query as they go on the request line, percent-escaped, so no line
  break or bidi character can be in it. At most 64 characters; a longer one is cut
  in the middle with `…`, which only the app can write, since the rest is ASCII.
  The fragment isn't sent, so it isn't shown. Nor is a `user:password@`;
- the button's label.

`URL` leaves `%2e` and `..` as written, and URLSession sends them so. When an
address also holds a character `URL` must escape, such as a space, it escapes
every `%` again. The confirmation shows that, because it's what goes.

The headers and body aren't shown.

## The sheet

It was a system `confirmationDialog`. On an iPhone that's a narrow popover with
its buttons pinned, and at the largest text size (`AccessibilityXXXL`) it showed
"Sends a OPTIONS request to http://…wwww" above **Send Request**, with the end of
the host scrolled out of view. Every smaller size was fine. Eric chose the app's
own sheet (2026-12-23), at every size and on every platform
(`HTTPActionSheet`). Its order and why are in `73-foreign-names.md`.

- **Cancel** is in the toolbar, which the Mac draws as a bar at the bottom of the
  sheet. Escape and, on iOS, swiping down dismiss.
- For VoiceOver the line above the destination and the destination are one
  element, a sentence. A bare host alone failed the accessibility audit as "not
  human-readable".
- **Send Request is no default action**, so Return doesn't send. The dialog gave
  it no role or shortcut either.
- **A press that moves the sheet isn't a tap.** With the sheet at the end of its
  scroll, a finger that rested on the button for 0.1 s, slid 30 to 100 points and
  lifted sent the request, while the sheet moved under it (iOS 27.3; found by the
  UI test's own scrolling, which sent one). The system cancels the press only
  where the sheet can still scroll. The button now does nothing unless the sheet
  is still. A flick that starts at once never sent.
- **Still open:** iOS can hyphenate a host where it wraps (`evil.ex-ample`, seen
  in Add Server), and the destination here is ordinary text too. The hyphen isn't
  in the host. Typesetting it as no language (`typesettingLanguage` with `zxx`)
  made no difference in Add Server.

## A double tap (#129)

Could the second tap of a quick double tap on an action's button press **Send
Request** as the sheet arrives? The button ignores a press while the sheet
scrolls. Until the Mac's guard (below), nothing in the app ignored one while the
sheet was presented.

**On iOS and iPadOS the system does.** No code was changed. Measured on the iOS
27.3 simulators, iPhone 17 and iPad Pro 11-inch. The sheet was in place
(`viewDidAppear`) 0.55 to 0.66 s after the action fired.

| The second touch comes down | What it reaches |
|---|---|
| 1 to 3 ms after the action | the message page, before there's a sheet |
| about 0.2 to 0.55 s after | nothing: the window never gets it |
| about 0.59 s and later, the sheet in place | the sheet. On the button, **it sends** |

- **75 double taps on each device.** The second tap was aimed where the button
  comes to rest, and 60, 150 and 300 points below it, along its way up. On the
  iPhone the action's button and **Send Request** overlap, so one spot was also
  tapped twice. On the iPad a blank was added above the action for the run, so
  that they overlapped there too. No tap that came down before the sheet was in
  place pressed anything.
- **With the animation slowed to a tenth** (`layer.speed`, about 5 s to
  present) it was the same all the way through: the first taps to reach the
  button came after `viewDidAppear`. Some early ones hit the dimming view, and
  on the iPad two of those closed the sheet, which sends nothing.
- **The controls.** A second tap 1.7 s later on the same spot sent, so the taps
  and the aim were right. With the presentation's animation turned off for the
  run, a second tap 0.2 s later sent, on both devices, so a quick tap that
  reaches the button would have shown.
- **How.** XCTest's public taps wait for the app to be idle, and `doubleTap()`
  leaves 1 to 3 ms, so neither can test this. A temporary UI test sent touches
  with XCTest's private event classes, one record a tap (it refuses two at
  once, and a second touch's start time inside one record was ignored), and the
  app logged what reached its windows. None of it was committed.

**Past about 0.6 s a second tap is a tap like any other**, on a sheet that has
arrived. That's slower than a double tap, and holding the button back longer
than the system does would be a new rule.

Not measured: a physical device, and Reduce Motion's cross-fade.

### On the Mac it could, and a guard stops it

Tested 2026-12-24 on macOS 27.3 with real clicks, in one run
of ten pauses between them:

| Pause | Without the guard | With it |
|---|---|---|
| 0 and 0.03 s | nothing sent | nothing sent |
| 0.08 to 0.5 s, all eight | **sent** | nothing sent |
| the control, 2 s after the sheet | | sent, as it should |

A pause of 0.08 s is about 0.12 s from press to press, an ordinary double click.

**Why.** A sheet takes about 0.34 s to be in place. The app handles no events
meanwhile, and the Mac holds a click and delivers it once the sheet is there
(measured with a small app outside the project).

**The guard** (`ArrivingClicksIgnored` in `HTTPActionSheet.swift`, Mac only):
**Send Request** takes no click until 0.4 s plus the reader's
`NSEvent.doubleClickInterval` after the sheet appears, 0.9 s at the usual
setting. Both, because the interval can be set shorter than the animation.

- **Hit testing is off, rather than the button disabled.** A press that starts
  too early never reaches the button, so letting go of it later sends nothing.
  A press through accessibility, as VoiceOver makes, still works at once.
- **It's dimmed meanwhile**, so a reader with a slow double-click setting sees
  why a click does nothing.
- **iOS is left as it is**, because the system already drops those touches.

`testAQuickDoubleClickOnAnActionSendsNothing` does it with real clicks, at every
gap in one run. It needs someone at the Mac, and the test runner needs
Accessibility permission. `HTTPActionSheetClickTests` needs neither: it posts
clicks inside the app, on the same view in a plain window.

**Other places a second click could land:**

- The system's alerts and confirmation dialogs follow the reader's own controls
  (delete read messages, remove a server or topic, mark all read, critical
  alerts). A publisher can't move those controls. Read in the code, not tried.
- **A `view` action or link to `ntfy://` opens Subscribe or Add Server** over
  the message, and the second click did land there: below.

### Subscribe and Add Server, opened by a message's link (#135)

Tested 2026-12-24 on macOS 27.3 with real clicks, on a `view` action moved under
the sheet's button, one run of the same ten pauses for each:

| Button | Pauses that pressed it, without the guard | With it |
|---|---|---|
| **Add** | 0.16, 0.25, 0.3, 0.4 and 0.5 s | none |
| **Subscribe** | 0.5 s | none |

The trip through Launch Services comes first, so a quick second click lands on
the message and only opens the link again, and which pauses get through varies.
Subscribe is disabled until it has read the servers; Add is filled in from the
start. Add contacted a server of the publisher's choice.

**The same guard is on Subscribe, Add and Test Connection**, through
`ignoresArrivingClicks()`. Test Connection wasn't in the issue: it's in the same
sheet and contacts the server too. Hit testing can be turned off on a toolbar
button, so the guard needed no change.

- It applies however the sheet was opened, by the reader's own ⌘N too. The sheet
  can't tell a link from a message from one opened elsewhere.
- Subscribe as the step after Add has its own wait, so a double click on **Add**
  shouldn't press it (read in the code, not tried).
- Subscribe's button is replaced by a spinner while it works, so after a failure
  it comes back with a new wait of 0.9 s.
- **The import step's Subscribe has it too (#138)**: it follows **Add** with every
  topic ticked. There the guard is around the button and the spinner, so it
  doesn't wait again after a failed import (seen in a small app outside the project).
- Paste, the sign-in choice and Suggest a Random Name aren't guarded: they change
  only the form.

**Diff review (2026-12-24)**, with the security-audit skill against run 5's
baseline, by the session that wrote the change: no findings.

## Tests

- `MessageTextTests`, tagged I19: methods, `f_60ee4def90_hostHeaderIsRefused`,
  `x_6836ee2aec_*`, `f_0b6e4b9cc9_*`, `f_cce0d298c3_longHost`, `unclearOrigin`.
- `HTTPActionWireTests`, tagged I19, reads the bytes with a listener on a port
  the system picks. **iOS only**: the Mac's test host is the sandboxed app, which
  may not listen, and the app gets no server entitlement for a test. It's also
  HTTP/1.1 only; what HTTP/2 does is in the table above. The encoding is checked
  on the `URLRequest` in `MessageTextTests`, which runs on the Mac too.
- **The recorder's timeout** ("no connection closed within 10 s", once in #129)
  was the recorder's own: it kept connections by `ObjectIdentifier`, and a new
  `NWConnection` can get a freed one's address. #130's thirty requests in a row
  made it happen ("4 of 3 closed"). It numbers them now.
- `MessageFlowTests`: at the default and the largest size, upright and on its
  side, wherever it scrolls the sheet to, a button that can be tapped has the
  destination's end above it; a slide from the button sends nothing; Cancel, and
  on the Mac Return and Escape.
- `HTTPActionSheetClickTests`, Mac only, tagged I19: a click as the sheet arrives,
  a press let go of late, a click after that, and an accessibility press.
- `LinkSheetClickTests`, Mac only, tagged I22: Subscribe, Add and Test Connection
  in a real sheet, a click as it arrives and one after. It fails for all three
  without the guard. `LinkTests.testAQuickDoubleClickOnALink…` does the first two
  with real clicks. It refuses to click unless `ntfy://` links open in the build
  under test: another copy would run on the reader's own data.
- `AccessibilityTests` audits the sheet with the main screens. On the Mac the
  audit fails the contrast of the two boxes, which measure 5.9:1 and 12:1 in its
  own screenshot, so they're listed as pixel-checked.
