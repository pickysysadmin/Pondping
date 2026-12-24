# Import subscriptions from the ntfy account (#79)

Every topic used to be typed three times: once in ntfy's web app, once on the iPhone and
once on the Mac. ntfy's web app has saved a signed-in user's subscriptions on the server
since v2.0.0, so Pondping now reads that list and offers it. This replaces the iCloud idea
in #66, which stays closed (#20, Deferred), and changes nothing in Principle 1: the
request already went to the reader's own server for Test Connection, and nothing goes
anywhere else.

## What the server answers

Checked on the dev instance on 2026-12-19 (ntfy with an admin token):

- `GET /v1/account` with a token or a username and password returns the account, with
  `subscriptions: [{base_url, topic, display_name}]`. The key is **left out** when the list
  is empty, and `display_name` can be null. The real body also carries `tokens`, `limits`,
  `stats`, `sync_topic` and more, none of which Pondping decodes.
- An anonymous request also gets **200**, with `{"username":"*","role":"anonymous"}`. So
  `NtfyAccount.isSignedIn` checks the role, and a missing role counts as not signed in.
- `POST`, `PATCH` and `DELETE /v1/account/subscription` exist. Pondping uses none of them:
  this is read-only. The session's check added a probe subscription with them and removed
  it again.
- Adding a subscription published nothing to the account's `sync_topic`, so Pondping
  doesn't listen to it. It reads the account at the two moments below.

## Where it shows

- **Import from Account…** in a server's menu (the ⋯ button on iPhone and iPad, right-click
  on the Mac), only for a server added with a sign-in. An anonymous request has no account
  to read, so a server without one is never asked.
- **After Add Server**, when the server was added with a sign-in and the account has
  topics this device lacks, the sheet goes to the same list before Instant Push. That's the
  "set up a new Mac" case. A failed read only skips the offer: the server is saved, and the
  menu item is there. A link's Add Server (#14) goes to Subscribe as before.

The list shows the account's topics on this server that this device isn't subscribed to,
all ticked, with Select All / Select None. Subscribe takes only what's ticked. A topic that
fails (a 401 or 403 from the access check) stays in the list, ticked, with the reason; the
rest leave it. On Add Server's stack the cancel button is **Skip**, because the server is
already saved.

## Decisions

- **Never subscribe automatically.** Each device's reader picks, so retention, mute and
  critical alerts stay per device. The quiet "3 new topics in your account" badge the issue
  left open wasn't built: it would read the account on every refresh, a request Pondping
  doesn't make today, for something the menu does on demand. Revisit if readers ask.
- **Read-only.** Pondping doesn't write subscriptions back to the account, and doesn't
  unsubscribe when one disappears from it. Two-way sync is a possible follow-up.
- **Each topic goes the typed path.** `SubscriptionManager.importTopics` runs the topic
  rule and the same access check as `subscribe`, then sets the account's display name as
  the local name of a topic it adds (never one already there, #127). The topics catch up together and the server's stream reconnects once
  (`SyncEngine.didSubscribe(_:serverID:)`), not once a topic. Since #91 the sheet doesn't
  wait for that, and the access checks share one deadline (`54-subscribe-without-waiting.md`).
- **Checkbox rows are buttons**, with the `isSelected` trait, not `Toggle`s. iOS has no
  checkbox style, and a column of switches reads as settings.

## The server may be hostile (#54)

- **Bounded read.** `NtfyClient.account()` goes through the client's `read`, capped at
  `singleBodyLimit` (1 MiB), with the same-origin redirect rule every `NtfyClient` request
  has (#69). A body that isn't an account is `malformedResponse`; a 404 (a server older than
  2.0) is nil.
- **Lossy and capped decoding.** One entry that doesn't decode is skipped, not the whole
  list, as `decodePoll` does for messages. At most `NtfyAccount.maxEntries` (500) are read (#105).
  A `base_url` over 2048 bytes or a topic over 64 is dropped while decoding.
- **`base_url` is the server's word.** An entry counts only when
  `NtfyServer.acceptedBaseURL` accepts its `base_url` for the **added** address: the same
  scheme, host and port (#49). Everything else is dropped and counted, and the sheet says
  how many ("1 topic on another server isn't listed"). Nothing in an entry ever creates a
  server or decides where a request goes: `importTopics` takes the server's ID, and the
  access check and sync use the stored server and its own credentials.
- **Topics** go through `NtfyTopic.isValid` (I2), and a topic listed twice is kept once.
- **`display_name`** is untrusted text: control characters and newlines become spaces,
  it's trimmed, cut to 128 characters (`maxDisplayNameLength`), and shown with
  `Text(verbatim:)`, never as markdown. Since #86 it's also cut at 1,024 Unicode scalars,
  and a link's name gets the same treatment (`15-links.md`).

### Threat model

G4 already says "a server-reported address decides nothing unless it matches the added
origin" and names `acceptedBaseURL`. **I28** (under S5, approved by Eric) narrows it to this
surface: only the added origin's entries, at most 500, topics through I2, display names cut
to 128 characters, nothing in an entry creates a server or chooses a host, and nothing
subscribed without a tap. Its tag is on `AccountImportTests.addedOriginOnly`. Replacing the
`acceptedBaseURL` check in `NtfyAccount.topics(on:)` with `true` failed that test and
`offered`.

## Tests

- `AccountImportTests`: decoding (subscriptions, the key left out, anonymous, broken
  entries, a list that isn't one, the 500 cap, display names), the added-origin rule over
  ten `base_url` spellings, invalid and repeated topics, and the manager (no request
  without a sign-in, already-subscribed topics left out, a refused read, an import with a
  refused topic and the stream reconnecting with both topics).
- `NtfyClientTests`: the request (`/v1/account`, the credentials), 404 as nil, 401, a body
  that isn't an account, one over the cap, and a redirect off the origin not followed.
- `ServerFlowTests.testImportFromAccount` (iPhone and iPad): with
  `-PondpingUITestAccount`, `OfflineNtfyAPI.account()` lists three topics on the server
  and one on another. Adding the server with a token offers the three, says one was left
  out, subscribes only what's ticked, goes on to Instant Push, and the server's menu then
  offers only the topic left unticked.
  - iOS offers to save the token from its secure field once the form leaves the screen, a
    sheet on iPhone and an alert on iPad, and it covers Instant Push's Done. The test
    answers Not Now. Readers see the same offer after any Add Server with a sign-in.
  - Done exists while the push to Instant Push still animates, so the test waits for it to
    be hittable.
- `LiveServerTests` skips the offer if its account has topics.
- Not run here: the Mac UI suite (it needs Eric at the machine).
