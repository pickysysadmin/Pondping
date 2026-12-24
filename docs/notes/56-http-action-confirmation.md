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
- CR, LF or NUL in a value, looked for in the bytes, because Swift reads CR LF as
  one character that equals neither;
- `Host`, `Content-Length`, `Transfer-Encoding` or `Connection`. A publisher who
  set `Connection: close` loses the button. `Host` used to be dropped and the
  rest sent; #122 reverses that.

Every other header is sent as is, the publisher's `Authorization` and `Cookie`
included.

**Left alone:** CFNetwork cuts a value at its first character outside Latin-1, so
`✅ done` goes out empty. Nothing is added to the request, and it predates #122.

## What the confirmation shows (F-0b6e4b9cc9, F-cce0d298c3)

It used to show the method and the whole host, and nothing of the scheme, port or
path, which the send kept. Now:

- the origin, as `WebOrigin.shown` gives it: `http://` and the port when they
  aren't the usual ones, and the last 40 characters of a longer host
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

## Tests

- `MessageTextTests`, tagged I19: methods, `f_60ee4def90_hostHeaderIsRefused`,
  `x_6836ee2aec_*`, `f_0b6e4b9cc9_*`, `f_cce0d298c3_longHost`, `unclearOrigin`.
- `HTTPActionWireTests`, tagged I19, reads the bytes with a listener on a port
  the system picks. **iOS only**: the Mac's test host is the sandboxed app, which
  may not listen, and the app gets no server entitlement for a test.
- `MessageFlowTests`: at the default and the largest size, upright and on its
  side, wherever it scrolls the sheet to, a button that can be tapped has the
  destination's end above it; a slide from the button sends nothing; Cancel, and
  on the Mac Return and Escape.
- `AccessibilityTests` audits the sheet with the main screens. On the Mac the
  audit fails the contrast of the two boxes, which measure 5.9:1 and 12:1 in its
  own screenshot, so they're listed as pixel-checked.
