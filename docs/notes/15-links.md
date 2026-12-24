# Topic links and Paste (#14)

Written 2026-11-29. Builds on #6's add-server and subscribe flows (`05-sync.md`) and
#13's deep-link plumbing (`12-routing-onboarding.md`).

## The format (`NtfyLink`)

- **`ntfy://` follows the ntfy Android app**, which is the only ntfy client that opens
  these links today. The rules come from its `DetailActivity` and `extractBaseUrl`, and
  from the table at docs.ntfy.sh/subscribe/phone:
  - `ntfy://<host>[:port]/<topic>` is `https://`. `?secure=false` (or `0`) is `http://`.
  - `?display=<name>` is a display name, with `+` read as a space, as Android's
    `Uri.getQueryParameter` reads it. `URLComponents.queryItems` doesn't, so the parser
    decodes it by hand. The name is bounded as an account's is (#86, see below).
  - **Exactly one path segment.** Empty segments are skipped, as `getPathSegments` skips
    them, so a trailing slash is fine and a path prefix isn't.
  - **A default port is dropped** (`:443` for https, `:80` for http), as Android drops it.
    Any other port is kept.
- **`https://` and `http://` links** are a topic's web address, for Paste only. Their
  port is kept as written, because `NtfyServerURL` keeps ports as typed for the topic
  hash (#3).
- **Refused:** credentials in the link (they'd reach the Keychain without the reader
  typing them), a fragment, an empty host, no topic, more than one segment, an invalid
  topic name (`NtfyTopic.isValid`, so percent-encoded characters fail too), and the
  paths ntfy reserves for its own pages (`app`, `docs`, `v1` and the rest of its
  `disallowedTopics`), so a pasted `https://ntfy.sh/app` isn't taken for a topic called
  "app". Unknown query parameters are ignored, as Android ignores them.
- ntfy-ios PR 51 (unmerged, MIT) parses the same format. Pondping follows its reading of
  `secure=0` and its refusal of credentials and fragments, and credits it in
  Acknowledgements alongside the other ntfy-ios PRs.

### The display name is bounded (#86)

The third audit (F-af8100944a) found that a link's name was only trimmed, so a link could
store one of any length, or one with newlines that the single-line field doesn't show.

- **`NtfyLink.init(parsing:)` passes it through `NtfyAccount.boundedName`** (#79): control
  characters and newlines become spaces, then it's trimmed and cut to 128 characters. It
  happens in the parser, not in `SubscriptionManager.subscribe`, so the name in the field
  is the one that's stored. A name the reader types isn't cut.
- **`boundedName` also cuts at 1,024 Unicode scalars** (`maxDisplayNameScalars`). One
  `Character` can hold any number of combining marks, so 128 characters alone was no limit
  on size. This covers account import too.
- **Characters that reorder text are removed** since #93 (`52-reordered-text.md`).

Tests: F-af8100944a in `NtfyLinkTests` and `AccountImportTests`.
I21 in `THREAT-MODEL.md` states the bound (approved by Eric), and the link test carries its tag.

## Where a link goes (`LinkDestination`)

| The link's server and topic | What opens |
|---|---|
| Subscribed already | The topic, through #13's `open(subscription:)`, with no sheet |
| Server added, topic not | Subscribe, with the server selected and the topic and name filled in |
| Server not added | Add Server with the address filled in, then Subscribe |

- **Servers match on the normalised address**, so `ntfy://Host/t` finds `https://host`.
  The port and the scheme count: `http://` and `:8443` are other servers.
- **Nothing subscribes, and nothing contacts a server, until the reader taps.** PR 51
  subscribes as its sheet appears. #14 asks for a confirmation, because a QR code on a
  wall shouldn't be able to add a topic, or make the app reach out to a server, just by
  being scanned. That's also why opening a link has no privacy cost: parsing is local,
  and the requests that follow are the ones Test, Add and Subscribe always made.
- **On the Mac, Subscribe, Add and Test Connection ignore clicks while the sheet
  arrives** (#135). A double click on a link in a message pressed them
  (`56-http-action-confirmation.md`).
- **A link that doesn't parse is ignored**, as Android ignores it. There's no sheet to
  explain it in. Paste does explain, inline under the button (`NtfyLinkError.message`).
- **It replaces any sheet that's up, the welcome included.** The reader
  opened the link to get to the topic. If they leave without adding a server, the welcome
  comes back at the next launch. If they add one, the welcome is finished and the
  notification prompt comes when the sheet closes (#110, `12-routing-onboarding.md`).

## Add Server opened from a link

- **The test also reads the topic** (`SubscriptionManager.checkAccess`), with the sign-in
  being added. A 401 or 403 stops the add while the sign-in fields are still on screen.
  Without it, a private topic would only fail one step later, in Subscribe, with the
  server already saved and no way back to its sign-in. A network failure is let
  through, for the reason `subscribe` gives (#6). `subscribe` now calls the same check.
- **Add goes on to Subscribe, not Instant Push.** The subscribe step is `SubscribeView`
  pushed onto Add Server's stack, with `close` passed in, because `dismiss` inside a
  pushed view only pops it. Instant Push is skipped on this path: whoever was sent a
  link is rarely the server's admin, and it's in Settings for whoever is. ntfy.sh takes
  the same path, since it has a topic to subscribe to as well.

## Paste

- **`PasteButton`, not a button that reads `UIPasteboard`.** Reading the pasteboard from
  code shows iOS's "Allow Paste" prompt every time. `PasteButton` is the system's own
  control and never prompts. Its title is fixed ("Paste"), so the section's header and
  footer say what it's for. It's the same control on the Mac.
- **In Subscribe**, a link to an added server fills in the fields. A link to a server
  that isn't added swaps the sheet for Add Server with the link (`addServerForLink`), the
  way the welcome swaps itself for Add Server.
- **In Add Server too.** With no servers, the Mac's Subscribe menu item is disabled and
  the empty sidebar offers only Add Server, so a paste there is the first-run path. It
  fills in the address and keeps the topic for the step after Add.
- XCUITest can press `PasteButton` on the simulator, so `LinkTests.testPasteLinkInSubscribe`
  covers it on iPhone and iPad. That test is iOS-only because it writes `UIPasteboard`.

## Registration and platforms

- `CFBundleURLTypes` in `Pondping-Info.plist`, with the scheme `ntfy` and the role Viewer.
  No `INFOPLIST_KEY_` setting can express it.
- **`RootView.onOpenURL` hands links to `AppEnvironment.openLink`**, which shows the
  Mac's window first and sets `linkRequest` with a token, like #13's `openRequest`. The
  launch task looks at it again after the sidebar loads, before the session restore, so
  a link that launched the app isn't lost.
- **Another app that registers `ntfy://` competes for it.** iOS gives the link to one of
  them, and which one isn't defined. The official ntfy iOS app doesn't register the
  scheme today (PR 51 is unmerged).
- **Universal links (opening `https://` links straight into the app) are out of scope.**
  They'd need an `apple-app-site-association` file on every reader's own server.
- **The in-app QR scanner is deferred** (#20). Nothing in ntfy generates QR codes yet, and
  the system Camera opens a QR code holding an `ntfy://` link once the scheme is
  registered.

## Tests

- `NtfyLinkTests`: the docs' table, ports, case, `+` and percent-encoding in `display`,
  IPv6, web addresses, every refusal, and `LinkDestination` across two servers that
  differ only by port.
- `TopicAccessCheckTests`: 401 and 403 stop the check, and a network failure doesn't.
- `LinkTests` (UI): a link filling in Subscribe, a link to a subscribed topic opening
  it, a link to a new server going through Add Server to Subscribe, and Paste.
  `XCUIApplication.open(_:)` delivers the URL the way the system does.
- **Checked by hand (2026-11-29):** a QR code scanned with the iPhone's Camera opens the
  filled-in flow (the simulator has no camera). On the Mac, `open 'ntfy://ntfy.sh/mytopic'`
  in Terminal with the window closed brings the window up on the right sheet, so SwiftUI
  does deliver `onOpenURL` to the `Window` scene, and `MainWindow.show()` is enough.
