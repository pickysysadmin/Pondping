# One type for names other people choose (#115)

Written 2026-12-22. #46, #49, #86, #93, #95 and #98 each cleaned one more value somebody else chose,
so a field nobody had listed was shown raw. An action's label was one of them.

## What happened on screen

Tried on an iPhone simulator (iOS 27.3) before the change, with the label as the title of the `http`
confirmation and the host in its message:

| Label | Standard text size | Largest text size |
|---|---|---|
| "Restart", 60 line breaks, "x" | **Host out of view, Send Request in view** | Not looked at |
| 4,000 characters | **Host out of view, Send Request in view** | Not looked at |
| 128 wide characters | Host visible, under 16 lines of label | **Host out of view, Send Request in view** |
| 1,000 combining marks on one letter | Host visible, nothing drawn over it | Not looked at |

So a clean, bounded label could still hide the host. **The dialog's texts were swapped**: the app's own
sentence, with the host, is the title, and the label is the message below it. Don't swap them back.

## The type

`ForeignName` (`Networking/UntrustedText.swift`) is made only by cleaning: one line, no control or
text-reordering characters, at most 128 characters and 1,024 scalars. It keeps no raw value, and it
isn't a `String`, so **the compiler is the check**: a view can't show one of these fields raw, because
there's no raw value to show. That's why there's no script for it.

What the compiler can't see is a *new* field declared as a `String`. A new short name from the network
must be declared as a `ForeignName`.

- **It's nil when nothing visible is left**, zero-width characters included, so each caller says what it
  shows instead. A button falls back to what it does: "Open Link", "Send Request", "Copy".
- **A file's name may have 256 characters.** At 128, a long real name lost its extension, which decides
  how the file opens.
- **Rows stored before this are covered**, with no migration: the snapshots and `NtfyAction`'s decoder
  clean on the way out.

## What was decided for each string

| String | Decision |
|---|---|
| Action label, attachment name | `ForeignName` |
| Topic name from a link or an account | `ForeignName` |
| Topic name the reader typed | Cleaned when read back too. It's the same column as the two above, so the store can't tell them apart. This narrows note 52 |
| Refused link's topic or scheme; reported `base_url` in Add Server | Through `ForeignName` |
| Title, body, tags | As sent: they're the publisher's own text (note 52, N11). Tag words are drawn on a line of their own, with nothing of the app's |
| `copy` value, `http` headers and body | Data, left alone |
| `http` method | A fixed list (#95) |
| Topic | ntfy's own rule, letters, digits, `-` and `_` |
| Relay error | A short code (#98) |
| Account's username and role, attachment's MIME type | Never shown |

## Hosts

**Changed by #121** (`78-web-origin.md`): `WebOrigin.shown` and `URL.shownDestination` show a host, with its
port and `http`, and a long one loses its beginning. Only the `http` confirmation still uses `shownHost`.

`URL.shownHost` is the one way to show a host from a URL: escapes stay visible, an international name is
in its `xn--` form, and nothing is removed. It's now also used for the `http` confirmation, the
refused redirect and the click button. `scripts/check-decisions.sh` fails on any other `.host(` call.

A server's own address goes through `NtfyServerURL.displayName`, which follows the same rule since #118.
It used to decode, so `ntfу.sh` with a Cyrillic letter looked like ntfy.sh in the sidebar, Settings,
Usage by Topic and Subscribe. Eric chose `xn--` everywhere (2026-12-22), knowing that a real
`bücher.example` shows as `xn--bcher-kva.example`. A link-local address's zone shows its `%25`.

## Tests

`ForeignNameTests`, `ReorderedTextTests`, and `MessageFlowTests.testALabelCannotHideTheHostInTheConfirmation`,
which runs at the largest text size with 60 line breaks in the fixture's label.
