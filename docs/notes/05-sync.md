# Servers, subscriptions and sync (#6)

These decisions were made on 2026-11-26 while building `Pondping/Sync/` and the
add-server and subscribe sheets.

## What's there

| File | Contents |
|------|----------|
| `Networking/NtfyAPI.swift` | The `NtfyAPI` seam (poll, config, credential check, live events), `NtfyAPIFactory`, `NtfyClient`'s conformance, and `OfflineNtfyAPI` for test launches |
| `Networking/NtfyClient.swift` | Adds `verifyCredentials()` (`GET /v1/account`) |
| `Sync/SyncEngine.swift` | Catch-up polls, one live stream per server, per-server state, per-topic 403 and 400 flags (#58), and how events are applied |
| `Sync/SyncProblem.swift` | Classifies errors as unauthorized (401), forbidden (403), unreachable, TLS, needs-HTTPS or other, with the sidebar's wording |
| `Features/Subscriptions/SubscriptionManager.swift` | Connection test, add and remove server (with the Keychain), subscribe, unsubscribe, rename, random topic names |
| `Features/Subscriptions/AddServerView.swift`, `SubscribeView.swift` | The sheets. `SubscribeView.swift` also holds `RenameTopicView` |
| `Persistence/SwiftDataStore.swift` | Adds `deleteMessages(sequenceIDs:)`, `markRead(sequenceIDs:)`, and handling for updates in `upsert` |
| `Pondping-Info.plist` | The ATS exception. It sits at the repo root, merged into the generated Info.plist |

## Decisions

**One stream per server, not per subscription.** The issue asks for one stream per
server on a multi-topic URL (`/a,b,c/json`). The architecture doc said one per
subscription. The issue won, and the doc is fixed. A multi-topic stream fails as a whole
when one topic returns 403, so on a 403 `SyncEngine` polls each topic once with
`since=latest`, flags the refused ones in `topicProblems`, and reopens the stream
without them. If no single topic is refused, the server is marked failed instead of
retrying in a loop. A 401 means the credentials were refused, which affects every topic,
so it fails the server.

**The stream opens before the catch-up runs.** The stream starts at `since=none`, and
each subscription's catch-up poll runs after the stream's `open` event. A message
published between the two then lands in one or both, and upsert removes the duplicate.
The other order leaves a window where a message is in neither. A reconnect after a drop
polls every topic again (#112, Eric's call on 2026-12-22). It used not to, because
`NtfySubscription` resumes from the last id it saw, but ntfy caps that replay at 10 MB and
doesn't say so on a stream (`61-sync-marker.md`).

**When sync runs.**
- `startLive()` runs at launch (from the root view's `.task`) and on `scenePhase ==
  .active`. A second call while already live does nothing.
- `stopLive()` runs on `.background`. `.inactive` (Control Centre, the app switcher, a
  Mac window losing focus) keeps the streams, so a glance doesn't cost a reconnect and
  a poll.
- `refresh()` comes from pull-to-refresh on iOS, and from the toolbar button and ⌘R
  on the Mac. It polls every subscription and reopens any stream that had given up, or whose topics
  have changed because a refusal cleared (#127). A
  second refresh while one is running waits for it instead of polling twice.
- There's no separate launch refresh. The first `open` triggers the catch-up, which
  is how missed messages arrive after a relaunch.

**Deletes, clears and updates.**
- An event older than the message the stored row holds doesn't apply (#99,
  `60-sequence-order.md`).
- `message_delete` removes the stored rows in that sequence.
- `message_clear` marks them read. The last-read marker stays where it is, because a
  clear means the notification was dismissed somewhere else, not that the reader got
  this far here.
- A message whose `sequence_id` names a stored row with a different id is an update. It
  rewrites that row in place under the new id, unread again, and `upsert` reports it as
  new, so the extension (#12) will show it.
- Events in a batch apply in arrival order, so a message that's republished after a
  delete survives.
- The since marker only moves on `message` events. A poll that ends on a delete repeats
  the delete next time, which does no harm. The exception is a poll that was cut short, and
  live messages don't move it until the topic has caught up (#100, `61-sync-marker.md`).
- A message the reader deleted on this device (#42) is skipped by `upsert`, through its
  `DeletedMessage` tombstone, until the marker has passed it. See `25-delete-messages.md`.

**Error classes.** `SyncProblem` keeps the cases the issue names apart: a refused
sign-in, a server that can't be reached, and TLS. It adds `forbidden` (403) and
`insecureConnection` (ATS refused a plain `http://` request). Each case has a title for
the server's header and a sentence for its footer.

**A refused `since=` marker (#58).** A catch-up poll that answers **400** to
`since=<id>` is retried once with `since=all`, and upsert skips what's already stored.
Checked against ntfy 2.38.3: a well-formed id the server doesn't know (a reset cache, a
replaced server) returns the whole cache with a 200, but a malformed one returns
`400 {"code":40008,"error":"invalid since parameter"}`. A real ntfy only hands out
valid ids, so this needs a server with another id format (the stand-in server in #53
used 11-character ids) or a corrupted marker. Before the fix, every catch-up for the
topic failed while its stream stayed green, and the 400 counted as server-wide, so it
also stopped the topics after it.
- A 400, like a 403, is a problem with one topic. If the retry at `since=all` is refused
  too, it's flagged in `topicProblems` (shown on the topic's row) and the other topics
  carry on. Unlike a 403, the topic stays in the live stream, which sends no marker.
- The marker isn't reset. It only moves forward in time, so it keeps the refused id
  until a newer message arrives, and each catch-up polls the topic twice until then.
  Resetting it would take a new store call for a case no real server is known to
  produce.
- There's no way to edit a server's address (only add or remove), so there's no
  "address changed" moment to reset markers at. If editing an address is ever added,
  clear its subscriptions' markers then too.

**ATS: local networks only.** `NSAllowsLocalNetworking` is on and
`NSAllowsArbitraryLoads` isn't. Apple's documentation says that key covers bare
hostnames, `.local` names, and IPv4 and IPv6 addresses, which since iOS 17 are
otherwise blocked. Only private, link-local and loopback addresses count, not public
ones, as checked on OS 27 in #51 (`31-ats-local-networking.md`). So a LAN server on
`http://192.168.1.5` or `http://ntfy.local` works, and `http://ntfy.example.com` or
`http://203.0.113.5` is refused with "Needs HTTPS".

**No trusting self-signed certificates.** A certificate problem gets a clear message,
but there's no "trust anyway" option. That would need a store of pinned certificates and
a trust-evaluation delegate shared with the NSE, which is a security decision bigger
than this issue. Using a certificate from a private CA installed on the device works
today.

**Add server.**
- Pressing Add always runs the connection test, so a server can't be saved untested.
- The test reads `/v1/config` (is the server reachable, is TLS fine, what's its
  `base-url`). When credentials are given, it then calls `GET /v1/account`, which
  answers 401 for refused credentials and 200 otherwise. A 404 there (an older server)
  passes.
- Editing any field throws away the old result.
- Credentials are written to the Keychain before the row is created, so a sync that
  starts as soon as the row appears can already read them.
- **ntfy never reports its `base-url`**, which was found against a real server.
  `/v1/config` always sends `"base_url": ""`: the server's `newConfigResponse` blanks it
  for the web app ("Will translate to window.location.origin"). #3 assumed the field
  carried the setting. So `reportedBaseURL` is always nil for a real server, and the
  topic hash uses the typed address. The sheet shows a note saying that address must
  match `base-url` in `server.yml` exactly, including any port. The mismatch warning
  stays, for a server that ever does report one. Since #49 a reported `base-url` on
  another scheme, host or port is ignored, not used (`29-reported-base-url.md`).
- `usesRelay` is `!isNtfySH`. No UI sets it yet (see #12 and #13 below).

**Subscribe.**
- The topic is checked with a poll at `since=latest`. A 401 or 403 stops the
  subscribe, because a subscription that can never sync is worse than an error now. A
  network failure doesn't stop it: the topic is added and syncs when the server is
  back, as ntfy's own apps do.
- A new subscription's first catch-up uses `since=all`, so it fills with the server's
  cache.

**Random topic names** are 20 characters from `a-z0-9` (about 103 bits). That's far past
what brute-forcing the relay's `sha256(base-url/topic)` can reach, and still short
enough to type into `curl`. The privacy tip is the subscribe sheet's footer.

**No per-topic emoji.** #5 passed this question on. It isn't in #6's scope, and the
monogram tiles already tell topics apart.

**Tests never touch the network or the Keychain.** A UI-test launch, and the unit-test
host, get `OfflineNtfyAPI` and `EphemeralCredentialStore`. The fixture subscribes to
ntfy.sh, which a real client would otherwise stream from on every run.
`OfflineNtfyAPI` answers every server, reports the typed address as its `base-url`, has
no messages, and connects its stream at once.

**macOS sidebar quirks**, found by the macOS UI run:
- A sidebar `List` on the Mac doesn't draw section footers. The server's problem and
  its no-instant-push label are a row at the top of its section instead, on every
  platform.
- A `Menu` in a Mac sidebar header swallows the whole header. AppKit reports the host,
  the dot and the button as one `MenuButton`, and a click anywhere on the header opens
  it. On the Mac, the server's actions are a right-click context menu on the header.
  iOS keeps the `…` menu.

## Tests

`SyncEngineTests` drives `StubNtfyAPI` (`PondpingTests/Support/StubNtfyAPI.swift`). That
stub is a scripted server with recorded polls and streams the test controls by hand,
running against an in-memory store. It covers:
- markers on the first and later polls
- the catch-up after a relaunch
- deletes, clears and updates, in arrival order
- 401, unreachable and TLS failures, and 403 on one topic, both on a poll and on the
  stream
- reconnecting
- stopping, and subscribing while live

`SyncEngineHTTPTests`, in the same file, runs the engine over the real `NtfyClient` and
`StubURLProtocol`, where the HTTP status matters: a 400 to `since=<id>` falls back to
`since=all` and the next topic is still polled, a topic refused at `since=all` too is
flagged without failing the server, and a 400 at `since=all` isn't retried (#58).

`SubscriptionManagerTests` covers the connection test, the push warning, add and
remove (including the Keychain), subscribing (refused or offline), rename, and random
names. `ServerFlowTests` (UI) adds a server and subscribes from a fresh install, fills a
random name, and checks the ntfy.sh label.

`SyncEngine.openStream` creates the event stream synchronously and only consumes it in
a task, so a test can drive the connection as soon as `startLive()` returns.

`NtfySubscriptionTests.backsOffWhileDown` from #3 flaked twice during this issue. A
subscription from an earlier test, cancelled while its zero-length sleep was finishing,
sent one more reconnect into the next test's handler and used up one of that test's
five scripted failures. The test now counts only requests for its own topic, and
asserts only the first five delays.

The same leak broke `initialSince` in #59: the first recorded request was a leftover
carrying an earlier test's `since=m1`. Now **every** test in `NtfySubscriptionTests`
subscribes on a topic of its own (`<name>-only`), serves only that topic (`serve`,
which also keeps a leftover from advancing an `installSequence`), and reads requests
through `requests(on:)`. Follow this for any new test there. It is a test artifact,
not an app bug: in the app the sleep is a real backoff, cancellation throws out of it,
and the loop exits without reconnecting.

Since #60 the stub itself guards every suite. `makeSession()` stamps each session with
a generation (an `X-Stub-Generation` header in `httpAdditionalHeaders`, which a
`URLProtocol` does receive), `reset()` starts a new generation, and a request from an
older session gets a 502 that isn't recorded or passed to the handler. The header is
left out of `RecordedRequest.headers`. For this to cover a test, its suite must call
`StubURLProtocol.reset()` in `init` and make its sessions after that, never in a
stored property's initializer, which runs before `init` (`AttachmentFetcherTests`
makes its fetcher in `init` for this reason). Every suite that uses the stub does
this, and any new one must too. The counter moves in `reset()`, not `install`, so a
session made before a handler is installed is still served. The per-topic filtering
in `NtfySubscriptionTests` stays as a second guard.

**Live check against a real server.** `LiveServerTests` (UI) is skipped unless the
environment names a server.
- It launches the app with `-PondpingLiveNetwork`. That's a real `NtfyClient`, with
  the UI-test in-memory store and ephemeral credentials, so it leaves nothing behind.
- It adds the server and subscribes through the sheets, and waits for the stream to go
  live.
- It then publishes **one** low-priority message and expects the unread count to rise
  without a refresh.

The feed details live only in the gitignored `.env`, never in the repository:

```sh
TEST_RUNNER_PONDPING_LIVE_SERVER=https://ntfy.example.com
TEST_RUNNER_PONDPING_LIVE_TOPIC=some-topic
TEST_RUNNER_PONDPING_LIVE_USERNAME=…   # or TEST_RUNNER_PONDPING_LIVE_TOKEN=tk_…
TEST_RUNNER_PONDPING_LIVE_PASSWORD=…
```

Run it with:

```sh
set -a; source .env; set +a
xcodebuild test -scheme Pondping -destination 'platform=macOS' \
  -only-testing:PondpingUITests/LiveServerTests
```

xcodebuild passes each `TEST_RUNNER_<NAME>` variable to the test runner as `<NAME>`.

There are two tests, and each publishes one low-priority message:

- `testPublishedMessageArrivesLive`: the published message arrives on the stream,
  without a refresh.
- `testMissedMessageArrivesAfterRelaunch`: it subscribes, quits the app, publishes,
  and relaunches. The topic comes back from disk, and the missed message is fetched.
  - The launches share state through `-PondpingLiveStore`. That's a store file in the
    app's own Caches folder (never the App Group), plus the Keychain under the
    test-only service `ca.pickysysadmin.Pondping.ntfy.uitest`.
  - `-PondpingLiveStoreReset` wipes both. The first launch passes it, and so does the
    teardown, which then relaunches on the persistent store to prove it's empty and
    resets once more to remove the empty file that launch made.
  - `KeychainCredentialStore.clearAll()` exists for that reset, and its unit test
    checks it leaves other services alone.

Both passed on 2026-11-26 on the Mac, against Eric's self-hosted server with a token.
The relaunch test checks the message arrives, not which `since=` value fetched it, so
the marker itself is covered by `SyncEngineTests.relaunchCatchUp`.

**The server header is one accessibility element**, labelled "host, Live" with the
identifier `sidebar.server.<host>`. The first live run couldn't find the dot by its own
identifier: AppKit had folded it into the host's text, with both identifiers glued
together. So the grouping is now deliberate, and the same on every platform.

## For later issues

- **#7**: Pane 2 is still a plain `VStack` stand-in. Give the real list
  `.refreshable { await environment.sync.refresh() }`. A message the reader has open
  can disappear when a `message_delete` arrives. Pop the detail if it does. Sync
  already reloads the sidebar after every write, so the list should reload alongside
  it.
- **#10**: `SyncEngine.apply` discards the `RemovalResult` from `deleteMessages`.
  Delete its attachment files there, as with prune. (Done: the `didRemove` closure.)
- **#12**: `/v1/config` never reports `base-url` (see above), so `hashBaseURL` is the
  typed address. Registering the hash is only right if the user typed exactly what the
  server's `base-url` says. Consider a way to confirm it, such as a test push through
  the relay after registering.
- **#12**: the NSE's single-message upsert also gets update handling (a new id on an
  existing `sequence_id` comes back from `upsert` as new). Decide whether a
  self-hosted server can set `usesRelay = false`, and add the switch to the server's
  options. There's no server detail screen yet, only the section header's menu.
- **#13**: background refresh calls `environment.sync.refresh()`. It works without
  live streams. `stopLive()` already runs on `.background`.
