# Pondping architecture

This document turns the **Decisions** in the roadmap epic (#20) into the picture every
session starts from. The epic is authoritative. If this document and the epic disagree,
fix this document. If a session deviates from a decision, record the deviation and the
reason in `docs/notes/`.

## What Pondping is

Pondping is an [ntfy](https://ntfy.sh) client for iPhone, iPad and Mac. It's written for
people who run their own ntfy server. Its premise (#1) is that **notifications are read
like an RSS feed**. You consume them the way you'd read news articles, with unread views,
a last-read marker and comfortable typography. They aren't a stream of toasts to swipe
away.

## Principles

1. **Privacy first.** There are no analytics and no third-party SDKs. Storage is
   local-only, with no iCloud sync. The push relay is content-blind: it never receives
   a message's title, body or attachments.
2. **Read like a feed.** There's a global unread view and per-topic unread counts, and
   a last-read marker, so tapping a notification lands where you left off (#8). Message
   bodies render as markdown (#7). Fonts and sizes are configurable (#9).
3. **Nothing disappears behind your back.** Attachments are downloaded and kept until
   the message itself is pruned (#10), unless you set a shorter attachment retention.
   Messages prune on a retention schedule you choose (#11, Never by default), never
   because a server-side cache expired.

## Platform and stack

| | |
|---|---|
| Platforms | iPhone, iPad, and **native macOS** (not "Designed for iPad"). Minimum OS 27 everywhere |
| Language | Swift 6, with default actor isolation `MainActor` and approachable concurrency |
| UI | SwiftUI |
| Storage | SwiftData, in the App Group container |
| Tests | Swift Testing (`PondpingTests`) and XCUITest (`PondpingUITests`) |
| Dependencies | **None.** No SPM packages |
| Distribution | Public App Store |

The app mirrors Pondscroll (`~/Documents/Gitrepos/Pondscroll`) in layout, design tokens,
settings and test scripts. Pondscroll's App Store screenshots in
`docs/appstore/screenshots/` are the visual reference. When Pondscroll already solves a
problem, copy and adapt its code rather than reinventing it.

Pondping is a fresh app, not a fork of
[ntfy-ios](https://github.com/binwiederhier/ntfy-ios). ntfy-ios is MIT-licensed, so its
logic can be borrowed with attribution in Acknowledgements. The upstream ntfy-ios pull
requests in scope are 24 (unread and badge), 50 (rename), 52 (QR code, #14), 56 (keep
attachments, #10), 59 (critical alerts, #15) and 60 (sort, search and copy).

## Identifiers

| | |
|---|---|
| Bundle ID | `ca.pickysysadmin.Pondping` (tests: `ca.pickysysadmin.PondpingTests`, `ca.pickysysadmin.PondpingUITests`) |
| Team | `8WB2PKB5YF`, with automatic signing |
| App Group | `group.ca.pickysysadmin.Pondping` |
| Keychain access group | `$(AppIdentifierPrefix)ca.pickysysadmin.Pondping` |

The Notification Service Extension (#12) is `ca.pickysysadmin.Pondping.NotificationService`,
and it lists the **same** App Group and Keychain group. That's how it reads the store and
the server credentials from its own process. See `11-push.md`.

## Code layout

```
Pondping/
  App/                       entry point, root view, app environment
  Design/                    palette, typography, spacing tokens          (#5, #9)
  Features/Subscriptions/    pane 1: servers, topics, unread views        (#5, #6)
  Features/Messages/         pane 2: list, detail, markdown, last-read    (#7, #8)
  Features/Settings/         the separate settings pane                   (#9–#11)
  Features/Onboarding/       the welcome and Instant Push setup           (#13)
  Features/Support/          the tip jar, from Pondscroll                 (#65)
  Persistence/               SwiftData models and store                   (#4)
  Networking/                ntfy API client, models, credentials         (#3)
  Sync/                      catch-up polls and live streams              (#6)
  Attachments/               download policy, fetcher, files, queue       (#10)
  Push/                      APNs registration, code shared with the NSE  (#12, #13)
  Resources/                 PrivacyInfo.xcprivacy and other bundled files
PondpingNotificationService/ the Notification Service Extension; it also compiles
                             the shared app files listed in project.xcproj (#12)
PondpingTests/               Swift Testing unit tests
PondpingUITests/             XCUITest
```

The UI follows Pondscroll: two panes (subscriptions and messages) in a
`NavigationSplitView`, with settings in a separate pane (a sheet on iOS and a `Settings`
scene on macOS).

## Data flow

```mermaid
flowchart LR
    subgraph Device
        UI[SwiftUI views] --> Store[(SwiftData store<br/>App Group container)]
        Sync[Sync] --> Store
        NSE[Notification Service Extension] --> Store
        Keychain[(Keychain<br/>shared group)] -.credentials.-> Sync
        Keychain -.credentials.-> NSE
    end
    Sync -- "JSON stream while open<br/>poll on background refresh" --> Server[ntfy server]
    NSE -- "poll by message ID" --> Server
```

- While the app is open, each **server** keeps one live JSON stream for all its
  subscriptions (`GET /<topic1>,<topic2>/json`, #6). When the stream opens, and on
  pull-to-refresh and background refresh (#13), each subscription catches up with
  `?since=<last id>`. See `05-sync.md`.
- Everything a view shows comes from the local store, so the app works offline and
  reading is never blocked on the network.

## Push architecture

Apple only delivers a push to the app whose APNs key signed it. A third-party app can't
use ntfy.sh's APNs credentials, so Pondping runs **its own relay**: a Cloudflare Worker
backed by D1, in [eric/Pondping-Relay](https://github.com/pickysysadmin/Pondping-Relay).
On the self-hosted ntfy server, the relay takes ntfy.sh's place as the upstream.

```mermaid
sequenceDiagram
    autonumber
    participant P as Publisher
    participant S as Self-hosted ntfy
    participant R as Pondping relay<br/>(Cloudflare Worker + D1)
    participant A as APNs
    participant N as Notification Service<br/>Extension (on device)

    P->>S: publish message to <topic>
    S->>R: POST /<sha256(baseURL/topic)><br/>empty body, X-Poll-ID: <id>
    R->>R: look up device tokens registered for the hash
    R->>A: alert, mutable-content: 1<br/>payload {hash, poll_id}
    A->>N: deliver push
    N->>S: GET <server>/<topic>/json?poll=1&id=<id>
    S-->>N: the message (authenticated, end to end over TLS)
    N->>N: store message, rewrite title and body
    N-->>A: show the real notification
```

Here's what each party learns:

| Party | Sees | Never sees |
|---|---|---|
| Self-hosted ntfy | everything (it's yours), plus which messages you read, as clears (#28, `19-read-sync.md`), and, only with Sync Deletes with Server on, which you deleted (#42, `25-delete-messages.md`) | |
| Pondping relay | topic hash, message ID, timing, device token, source IP, app version (the `User-Agent` of its registration requests, #67) | topic name, server URL, title, body, attachments, credentials |
| Cloudflare and Apple | the same as the relay, plus the APNs payload `{hash, poll_id}` | message content |

### Setting up a server

The server admin adds one line to `server.yml`:

```yaml
upstream-base-url: "https://<relay host>"
```

Nothing else changes on the server.

### Relay design points

- **Content-blind.** The request body ntfy sends upstream is empty. The relay only
  forwards a hash and a poll ID, and the device fetches the content from its own server.
- **Brute-force caveat.** A topic hash is `sha256(baseURL/topic)`. A guessable topic on
  a known server can be recovered by hashing candidates, so the app encourages random
  topic names.
- **Open, with no signup.** Per-hash and per-IP rate limits protect it.
- **Device registration.** The app registers `{hash, device token}` pairs for each
  subscription, and unregisters them when you unsubscribe (#12, Relay#2).
- **APNs from Workers.** APNs over HTTP/2 works from deployed Workers but **not** from
  local `wrangler dev` ([workerd issue 4841](https://github.com/cloudflare/workerd/issues/4841)).
  Integration tests run against the APNs sandbox from a deployed preview.
- **CPU budget.** The ES256 provider JWT is cached for about 50 minutes, because the free
  tier allows 10 ms of CPU per request.
- **Free-tier fit.** The free tier allows 100k requests a day. APNs sends count as
  subrequests, not requests. The $5/month plan is the upgrade path.
- **CI/CD.** Forgejo Actions runs the tests and `wrangler deploy` (Relay#5).

### Topics on hosted ntfy.sh

These are supported, but **without instant push**, because ntfy.sh only pushes to the
official app. They get the live stream while the app is open plus background refresh, and
the UI labels them clearly.

### Known trade-off

`upstream-base-url` takes a single value, so a server pointed at the Pondping relay stops
waking the official ntfy app. Relay#6 (post-v1) adds opt-in forwarding of the empty poll
request on to ntfy.sh.

## Deferred

- **JWE end-to-end encryption** (#19): **won't implement** (2026-12-04). ntfy has no
  native encryption, and the format proposed in
  [ntfy issue 69](https://github.com/binwiederhier/ntfy/issues/69) (JWE `dir` /
  `A256GCM`) isn't settled upstream. Building against a moving spec risks shipping a
  format nobody else publishes, and it would add work to the memory-constrained
  extension (`17-extension-memory.md`). Reopen #19 if ntfy settles on a format.
- **Relay forwarding to ntfy.sh** (Relay#6).

## Project setup decisions (#2)

These were made while scaffolding, on 2026-11-25.

- **Project format.** `Pondping.xcodeproj/project.xcproj` is Xcode 27's text project
  format, copied from Pondscroll. It's readable JSON, so it can be edited by hand. The
  three top-level folders are file-system synchronized groups, so any file you add under
  `Pondping/`, `PondpingTests/` or `PondpingUITests/` joins its target automatically.
- **No `.gitkeep` files in synchronized folders.** Xcode copies every non-source file in
  a synchronized folder into the app bundle, and several `.gitkeep` files collide at
  `Pondping.app/.gitkeep` and fail the build. Each empty feature folder holds a
  comment-only Swift file (for example `Networking/Networking.swift`) that says what
  belongs there and which issue fills it. Delete that file when the folder gets real
  code.
- **The unit tests run serially.** `Pondping.xctestplan` marks `PondpingTests` as not
  parallelizable and `PondpingUITests` as parallelizable, as in Pondscroll. The network
  tests in #3 will stub a shared `URLProtocol`, which can't run in parallel.
- **Entitlements.** `Pondping.entitlements` has the App Group and the Keychain group, and
  nothing else yet. `aps-environment` and time-sensitive notifications arrived with #12,
  and the critical-alerts entitlement comes with #15 once Apple approves it.
- **License.** GPL-3.0-or-later, the same as Pondscroll. `CONTRIBUTING.md` asks
  contributors for the same App Store distribution grant. `SECURITY.md` was
  added on 2026-12-25, before the public GitHub mirror. Its "known limitations" section
  sums up the risks accepted in `THREAT-MODEL.md`, so update the two together.
- **App icon.** It hasn't been designed yet. `AppIcon.appiconset` has its iOS and Mac
  slots but no images. It's needed before App Store prep (#18).
- **macOS sandbox.** The app is sandboxed with the hardened runtime and has outgoing
  network connections only. `NSLocalNetworkUsageDescription` is set because a
  self-hosted server is often on the local network.
