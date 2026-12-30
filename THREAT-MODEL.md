# Threat model: Pondping
<!-- threat-model-format: 1 -->

## System
An ntfy client for iPhone, iPad and native macOS (minimum OS 27), distributed through the public App Store. One
multiplatform SwiftUI/SwiftData app plus a Notification Service Extension (NSE) that share an App Group container
(the store and attachment files) and a Keychain access group (server credentials). It talks to the reader's own
ntfy servers (JSON stream while open, polls on refresh, poll-by-ID from the NSE) and registers topic hashes with
the content-blind Pondping relay (separate repo, its own THREAT-MODEL.md). When Settings appears it asks the App
Store, through StoreKit, for the five tip products (#65); a tip is bought through StoreKit's own sheet and verified
on the device, and nothing about it reaches the relay or any other server of ours. No analytics, no third-party
SDKs, no SPM dependencies, no iCloud sync (CLAUDE.md, Principles). Sandboxed with the hardened runtime on both targets.
`PondpingTests/`, `PondpingUITests/`, `scripts/` and `docs/` do not ship.

## Principals
- P1 Publisher: anyone who can publish to a topic the reader follows (on a server with ntfy's default
  `auth-default-access: read-write`, as on ntfy.sh, anyone who knows the topic name; with ACLs, anyone with write
  access). Controls: every field of a message (title, body, `content_type` markdown, tags,
  priority, `click`, `actions` with URL, method, headers and body, `attachment` URL, name, type, size and
  expiry, the `apple` options `critical` and `volume`). Trusted for: nothing.
- P2 Link sender: whoever gets the reader to open an `ntfy://` link (QR code, Safari, Messages) or paste text
  into Add Server or Subscribe. Controls: the link's host, port, topic, `secure` and `display`. Trusted for:
  nothing.
- P3 Relay or APNs sender: the Pondping relay, Apple, or anyone holding the relay's APNs key. Controls: the APNs
  payload's `hash` and `poll_id`, and push timing. Trusted for: nothing about content (the relay never sees it).
- P4 Network attacker: on the path to an `http://` server on the local network, which ATS allows
  (`NSAllowsLocalNetworking`); https servers are protected by TLS (no certificate pinning: the system
  trust store decides). Controls: plaintext traffic to http servers. Trusted for: nothing.
- P5 ntfy server: a server the reader added (self-hosted or ntfy.sh), possibly compromised. Controls: every
  response (NDJSON polls and stream, `/v1/config` including its reported base URL, status codes, redirects,
  attachment bytes and headers, `message_delete` and `message_clear` events). Trusted for: the content of its own
  topics and the credentials the reader gave it; not for anything belonging to another server.
- P6 Other apps on the device: can register `ntfy://` too, and can open `ntfy://` links. Trusted for: nothing.
- P7 The reader (device owner): adds servers, credentials, topics, the relay URL, opt-ins and settings. Trusted
  for: everything on the device.
- P8 Maintainer (Eric): signs and ships the build; no CI pipeline is in this repository. Trusted for: everything.
- P9 App Store (Apple, through StoreKit): Controls: whether the tip products exist, their names and prices, the
  purchase sheet, and the transactions StoreKit delivers (verified on the device). Trusted for: purchases and their
  signatures; a tip unlocks nothing and changes nothing in the app beyond a thank-you held in memory.

## Assets
- A1 Server credentials (username/password or token) in the Keychain: read and publish rights on the reader's
  servers.
- A2 Message history, read state and attachment files in the App Group container: private content.
- A3 The privacy promise (CLAUDE.md principle 1): nothing leaves the device except requests to the reader's own
  servers and the relay registration `{token, platform, env, hashes}` with a `User-Agent: Pondping/<version>`
  header; the relay never sees content.
- A4 The critical-alert promises made to Apple (docs/notes/13-critical-alerts.md): losing them risks the
  entitlement, and a wrong critical alert wakes the reader.
- A5 Notification integrity: a notification shows only what the reader's own server sent for that topic, at the
  loudness the reader chose.
- A6 Which topics the device follows (the topic-to-device link the relay holds as hashes).
- A7 Availability of the NSE within its memory and time limits (docs/notes/17-extension-memory.md), and of the
  device's storage.

## Wanted
- W1 Something new leaves the device: a value reaching a party other than the reader's own server for that data,
  or the relay receiving more than `{token, platform, env, hashes}`. Where: S1, S2, S3, S4, S7. Why: principle 1
  (CLAUDE.md: "If a change would send anything new off the device, stop and ask").
- W2 A notification becomes critical, or louder than its priority and mute state allow, against a rule in
  docs/notes/13-critical-alerts.md. Where: S2. Why: principle 3.
- W3 A server's credentials are sent to another host (an attachment URL, a redirect, a reported base URL, an
  `http` action, a link) or become readable outside the shared Keychain group. Where: S3, S4, S6, S1. Why: A1.
- W4 Content from a publisher or server makes the app contact a third-party host without a reader tap (remote
  markdown images, automatic external attachment downloads, `http` actions, links). Where: S3, S4, S5. Why:
  stated in docs/notes/06-messages.md, 09-attachments.md, 15-links.md.
- W5 A push payload or server response makes the NSE fetch from a host other than the stored server, or files a
  message under another subscription or server. Where: S2, S1. Why: A5.
- W6 Hostile server or publisher input escapes its bounds: path traversal in attachment paths, unbounded memory
  in stream, poll or NSE parsing, a crash that stops a topic syncing. Where: S1, S2, S3. Why: A2, A7;
  the standing rule against it is G4 (#54, docs/notes/33-hostile-servers.md).
- W7 Opening a link or pasting text subscribes, adds a server or contacts a server without the reader's
  confirmation. Where: S5. Why: stated in docs/notes/15-links.md.

## Not wanted
- N1 Recovering a guessable topic name from its hash `sha256(baseURL/topic)`. Reason: inherent; the app
  encourages random topic names. Source: docs/notes/00-architecture.md "Brute-force caveat".
- N2 Another app that registers `ntfy://` receiving links meant for Pondping. Reason: iOS picks one handler and
  which one is undefined. Source: docs/notes/15-links.md.
- N3 The ntfy server reading message content (no end-to-end encryption). Reason: JWE (#19) won't be implemented
  until ntfy settles a format. Source: docs/notes/00-architecture.md "Deferred".
- N4 UI-test launch arguments (`-PondpingUITesting`, `-PondpingLiveNetwork`, `-PondpingLiveStore`, the
  `UITestFixture` and `StoreScreenshotFixture` arguments) in release builds. Reason: only a launcher running as the reader can pass them (on iOS
  no other party can), so no boundary is crossed; they switch to an
  in-memory store, a separate Caches store or a separate Keychain service and never touch the real store or
  credentials. Source: owner review (#45); `Pondping/App/AppEnvironment.swift`.
- N5 Copy actions and Copy Message writing to the general pasteboard without local-only or expiry flags. Reason:
  it happens only on the reader's tap, and the value goes where the reader asked. Source: audit 1 (F-62757330a2),
  owner review (#45).
- N6 A server resetting the stream's reconnect backoff with `open` events. Reason: that server already controls
  an unbounded stream on the same connection, so it gains no new cost to impose. Source: audit 1 (F-8e8978a00d),
  owner review (#45).
- N7 A server or publisher changing its own topic's history: `sequence_id` updates replace an earlier message.
  Reason: P5 is trusted for its own topics' content and `sequence_id` updates are ntfy's design; it stays
  within one subscription (I5). A future `time` is no longer accepted here: it's limited as it's stored
  (I6c, #116).
  Source: audit 1, owner review (#45).
- N8 Plain http to a local-network server the reader added, and a relay URL the reader set to any host. Reason:
  the reader (P7) chose them; ATS still refuses http to a public host (I25). Source: audit 1, owner review (#45).
- N9 URLSession's default `User-Agent` and `Accept-Language` headers on an `http` action the reader confirmed.
  Reason: sent only on the reader's tap, to the host the confirmation showed. Source: audit 1, owner review (#45).
- N10 The store and attachment files being readable after first unlock (`completeUntilFirstUserAuthentication`,
  the OS default for the store since there is no data-protection entitlement). Reason: the NSE has to write
  them while the device is locked. Source: owner review (#45).
- N11 A message's title, body or tags containing characters that reorder text. Reason: they're the publisher's
  own content, shown as sent, and removing them could break legitimate right-to-left text. Source: owner
  review (#93).

## Validation
- V1 A finding names the principal, the exact input (message JSON field, HTTP response, APNs `userInfo`, URL or
  pasted text), and the code path from the entry point to the sink.
- V2 A privacy finding names the value and the host or log it reaches, against CLAUDE.md principle 1 and the
  "what each party learns" table in docs/notes/00-architecture.md.
- V3 A loudness finding names the rule in docs/notes/13-critical-alerts.md that it breaks and the message
  fields that trigger it. Note that critical alerts are compiled out unless the `CRITICAL_ALERTS` flag is set.
- V4 Check with `scripts/run-tests.sh unit` (Swift Testing; network stubbed through
  `PondpingTests/Support/StubURLProtocol.swift`, sample NDJSON in `PondpingTests/Fixtures/ntfy-poll.ndjson`;
  existing tests such as `AttachmentFilesTests`, `PushHandlerTests`, `CriticalAlertsTests`, `NtfyLinkTests`).
  Never run two test runs at once (CLAUDE.md).
- V5 Pondping has one user, so its trust boundaries are the reader's promises, not other users' data. A change
  that breaks a Wanted entry with a path that reaches it is at least `high`: something new leaving the device
  (W1, A3), a louder alert than the rules allow (W2, A4), credentials reaching another origin (W3, A1), a
  notification fetched from or filed under the wrong server (W5), or an action taken without the reader's
  confirmation (W4, W7). The `CRITICAL_ALERTS` flag (V3) and the reader's opt-ins are the documented deployment
  and don't lower the rating. Source: owner review (#67).
- V6 Removing or weakening a check that an invariant's "Enforced:" names is a finding even when another layer
  still holds today: the invariant records the owners' choice to keep every layer. Name the layer that remains,
  and rate the finding by what would happen if that layer failed, usually `medium`. Source: owner review (#67).

## Surfaces
### S1 ntfy client, sync and store
- paths: `Pondping/Networking/NtfyClient.swift`, `Pondping/Networking/NtfyAPI.swift`, `Pondping/Networking/NtfyMessage.swift`, `Pondping/Networking/NtfyServer.swift`, `Pondping/Networking/NtfySubscription.swift`, `Pondping/Networking/NtfyError.swift`, `Pondping/Networking/WebOrigin.swift`, `Pondping/Networking/SameOriginRedirect.swift`, `Pondping/Networking/UntrustedText.swift`, `Pondping/Sync/*.swift`, `Pondping/Persistence/*.swift`
- reached by: P5, P1, P4
- input: NDJSON poll and stream bodies, `/v1/config`, status codes; publisher fields inside each message
- invariants:
  - I1 A server address is `http` or `https` with a host and no user info, query, fragment or path, and is
    normalised before it is stored or hashed. One without a clear origin (I15a) is refused, as is a link to one; a
    server stored before that rule isn't contacted, and keeps its messages until the reader removes it (#121).
    Enforced: `Pondping/Networking/NtfyServer.swift` `NtfyServerURL.init`; `Pondping/Networking/NtfyLink.swift`
    `NtfyLink.init(parsing:)`; `Pondping/Sync/SyncEngine.swift` `unusableAddress`.
  - I2 Topics and sequence IDs match `[A-Za-z0-9_-]{1,64}` before they go into a URL path. Enforced:
    `Pondping/Networking/NtfyServer.swift` `NtfyTopic.isValid`, `NtfyServerURL.url(topics:suffix:)`;
    `Pondping/Networking/NtfyClient.swift` `clear`, `delete`.
  - I3 A stream line over 1 MiB ends the connection with an error, and at most
    `NtfyClient.maxBufferedStreamLines` decoded lines wait for sync; past that the connection ends and
    reconnects from the last message taken (#70). Enforced: `Pondping/Networking/NtfyClient.swift`
    `stream`, `maxLineBytes`, `maxBufferedStreamLines`; `Pondping/Networking/NtfySubscription.swift` `events`.
  - I4 A line that does not decode is skipped rather than failing the response, and control events are dropped
    from polls. Enforced: `Pondping/Networking/NtfyClient.swift` `decodePoll`, `poll`.
  - I5 A streamed message is filed only under the subscription on that server whose topic it names, and a
    server's `message_delete` or `message_clear` touches only that subscription's rows. A server's message
    times decide how far Mark All as Read marks only that subscription: each topic has its own cutoff (#83). The
    message list's Mark All marks only what it read for the scope and muted-topics rule on screen: after the scope
    changes, while the new one loads, or if that load fails or is cancelled, it marks nothing, and an open
    confirmation marks no more than was listed when it opened (#127). The cutoffs are read before the rows, so a
    message stored while the list loads isn't marked with them (#138). They carry the last row stored by then, and
    a message stored after it isn't marked whatever its time (#140). Two exceptions, both only for a time no later
    than the topic's cutoff: an update sent in the cutoff's own second to a message already stored, and a message
    the extension is in the middle of saving as the cutoffs are read.
    Enforced: `Pondping/Sync/SyncEngine.swift` `runStream` (`byTopic`), `apply(_:to:advancesSyncMarker:)`;
    `Pondping/Persistence/SwiftDataStore.swift` `readCutoffs`, `markAllRead`;
    `Pondping/Features/Messages/MessageListModel.swift` `load`, `markAllChoice`, `markAllRead`;
    `Pondping/Features/Messages/AllReadMarker.swift` `markAllRead`.
  - I6 The `Authorization` header carries only the credentials of the client's own server. Enforced:
    `Pondping/Networking/NtfyClient.swift` `makeRequest`.
  - I6a A server's retryable refusal (429, 5xx, 408, no network) of a read clear or a server delete
    defers only that server's queued rows: the drain skips them, the next fetch leaves them out, and
    other servers' rows are still sent; a message's server-chosen `time` orders the queue but can't
    hold back another server's rows (#72). Enforced: `Pondping/Sync/OutboxSender.swift` `drain`;
    `Pondping/Persistence/SwiftDataStore.swift` `pendingClears`, `pendingDeletes`.
  - I6b One server's slow answers delay only its own work. Each server has a lane: its catch-up, each outbox's
    rows and its automatic downloads run beside other servers', so none waits for another's answer (#114). What
    lanes share isn't held while waiting for a server: decoding and storing polls (`pollWork`, two at a time).
    Disk room is the exception, below. Every bounded read has a wall-clock deadline (`boundedData`,
    `withBoundedChunks`), and so do a server's catch-up, a clear or delete, a push check's steps and an automatic
    download (`withDeadline`) (#81). Storing an answer goes in calls of at most `storeChunk` (500) events and stops
    between them when cancelled, and a server's stream reloads the panes at most every `arrivalInterval` (250 ms)
    (#105). A stream's own catch-up has the server's deadline too, which bounds how long one catch-up holds back the
    server's live messages, and the retry that follows starts from a different topic each time. It bounds each
    catch-up, not a run of them: see the accepted delay below (#139). Mark as
    Read on a notification waits 5 s for its clear and leaves the rest queued (#127). The relay counts as a server
    here: the panes' reload and the return to the front don't wait for it, a
    wait for a registration ends when its caller is cancelled, and an old relay's `DELETE` doesn't hold up the
    relay in use (#102).
    Accepted delay: iOS's background refresh takes its steps in turn within about 30 s, so a server that stalls can
    use up a step's limit (8 s for catch-up, 3 s for each outbox, 10 s for the relay) before the next step starts.
    A publisher who keeps a topic behind and floods it can overflow the stream's buffer over and over, and each
    reconnect starts another catch-up of up to 120 s, so the same server's other live messages arrive late, in small
    groups. None are lost (#139).
    A pull-to-refresh ends with its slowest server (120 s at most), but the others' messages show as they arrive.
    Push checks run one at a time (30 s a step). A download holds the disk room reserved for it (G3) until its
    deadline (30 minutes at most), which others notice only when room is short. Enforced:
    `Pondping/Sync/ServerLanes.swift` `run`; `Pondping/Networking/BoundedRead.swift` `boundedData`,
    `withBoundedChunks`, `WorkLimit`; `Pondping/Networking/NtfyClient.swift` `pollWork`;
    `Pondping/Networking/Deadline.swift` `withDeadline`; `Pondping/Sync/SyncEngine.swift` `performRefresh`,
    `catchUpWithinDeadline`, `runStream`, `retryCatchUp`, `shortDeadline`, `apply`, `storeChunk`;
    `Pondping/App/AppEnvironment.swift` `markReadSendLimit`; `Pondping/Sync/OutboxSender.swift` `send`,
    `drain`; `Pondping/Push/PushHealthCheck.swift` `perform`; `Pondping/Attachments/AttachmentDownloader.swift`
    `startOrExtendSweep`; `Pondping/App/AppEnvironment.swift` `didBecomeActive`, `arrivalReload`;
    `Pondping/Sync/BackgroundRefresh.swift` `relayLimit`, `outboxLimit`; `Pondping/Push/PushRegistrar.swift`
    `waitUntilIdle`, `startUnregisters`.
  - I6c A message that isn't stored, has no stored row in its sequence, and is more than
    `lateArrivalAllowance` (60 s) older than its subscription's sync marker is not stored again, whichever path
    returns it: a poll, the stream resuming from its own cursor, or the NSE's fetch by id. Nearer the marker or
    past it, a tombstone keeps out a message the reader deleted, retention or Delete All Read removed, or the
    server deleted (unless published in the delete's own second), so those stay gone; one the cap trimmed there
    can return until the next trim, as can a trimmed one whose own time is still in the future. The check is
    never off: a stored message's time, and so the marker's, is limited to the device's clock plus
    `futureAllowance` (30 s), or a millisecond past the marker if that's later, while tombstones go by the
    server's own time (#84, #99, #116). Enforced: `Pondping/Persistence/SwiftDataStore.swift` `upsert`,
    `lateArrivalAllowance`, `futureAllowance`, `tombstoneFloor`, `deleteMessages`;
    `Pondping/Persistence/Snapshots.swift` `orderTime`.
  - I6d An event applies to a sequence only if it is not older, by the server's own times (not limited ones, #116), than the message the
    stored row holds, whichever path delivers it: an older message doesn't replace the row, mark it unread or
    add a second one, an older `message_delete` doesn't remove it, and an older `message_clear` doesn't mark it
    read. Times are whole seconds, so events in the same second apply in arrival order. A message delivered again
    keeps the sequence it was stored in, so a server can't move stored messages into one (#124). Rows that
    already share one (a store from before that) are separate messages: an update rewrites the newest, and a
    delete or clear reaches each of them at or before its time. The reader deleting one of them sends no server
    delete, which would take the others. New content stored in a
    sequence cancels a server delete or read clear still queued for it (#99), and neither is sent unless its topic has
    been caught up since the app last may have missed something there: a launch, leaving the front, a dropped stream, a
    device's sleep, a live message that couldn't be stored, or the end of a background refresh. With no stream
    connected, a catch-up counts for 30 s. Only a topic the server refuses to let the reader read (401, 403, or 400
    for every marker) is let go without one. Just before each request the store is asked whether that exact row is
    still queued, and only that row is finished (#123). Not covered: an update the app hasn't stored when the request
    goes: published after the catch-up, waiting to be read while the stream's own catch-up runs (120 s at most),
    lost on a connection that hasn't been noticed as dead (90 s at most), or
    skipped when the stream reconnects after its buffer overflowed, which doesn't poll. ntfy has no conditional delete
    or clear. Enforced: `Pondping/Persistence/SwiftDataStore.swift` `upsert`,
    `isSuperseded`, `deleteMessages`, `markRead`, `isQueued`, `finishPendingDeletes`, `removePendingClears`,
    `fetchNewestRows`, `sharedSequences`; `Pondping/Persistence/Snapshots.swift` `apply(_:latestTime:)`;
    `Pondping/Sync/OutboxGate.swift` `open`, `close`, `closeAll`, `closeExpiring`;
    `Pondping/Sync/SyncEngine.swift` `apply(_:to:advancesSyncMarker:)`, `holdsOutbox`, `release`, `stopListening`,
    `closeOutboxes`, `noticeSleep`, `backgroundRefreshDidEnd`; `Pondping/Sync/OutboxSender.swift` `drain`, `send`.
  - I6e A subscription's sync marker never moves past a message that wasn't fetched, except one ntfy left out
    of its answer. A poll Pondping cuts short (16 MiB, 60 s or 20,000 lines) says so and is carried on from its last event,
    delete and clear events included, for at most `maxPollsPerCatchUp` (4) polls a catch-up. Until a topic has caught up since its stream connected, or reconnected after a drop, its live
    messages are stored without moving the marker (#100). Not covered, because ntfy leaves them out of the
    answer: a scheduled message whose time is before the marker's, and the oldest messages of a replay over
    ntfy's own cap (10 MB a topic by default). When a poll's answer says so (`X-Messages-Truncated`), the topic
    carries a notice until the reader dismisses it, unless everything left out is from before the subscription
    (#109). The live stream's replay has the same cap and no such header, so a reconnect after a drop polls every
    topic (#112). The immediate reconnect after the stream's buffer overflows (#70) doesn't, so messages ntfy
    leaves out of that replay are still missed without a word.
    Enforced: `Pondping/Networking/NtfyClient.swift` `poll`, `NtfyPollEnd`;
    `Pondping/Sync/SyncEngine.swift` `catchUp`, `topicsBehind`, `maxPollsPerCatchUp`, `runStream`;
    `Pondping/Sync/MissedMessages.swift` `note`, `dismiss`, `retain`;
    `Pondping/Persistence/SwiftDataStore.swift` `resumeSync`.
  - I6f A server or topic the reader removed gets no more requests from work already under way (#103). Removing it
    closes its lane, which cancels what runs there and refuses anything new: catch-up, both outboxes, automatic and
    tapped downloads, the push check's publish, and an import's or a subscribe's checks (#114). A refresh reopens
    streams only from a fresh read. Enforced: `Pondping/Sync/ServerLanes.swift` `run`, `close`;
    `Pondping/Features/Subscriptions/SubscriptionManager.swift` `removeServer`, `unsubscribe`, `importTopics`;
    `Pondping/Sync/SyncEngine.swift` `performRefresh`, `catchUp`; `Pondping/Sync/OutboxSender.swift` `send`;
    `Pondping/Push/PushHealthCheck.swift` `perform`; `Pondping/Attachments/AttachmentDownloader.swift` `attempt`.
  - I6g Decoding a response is bounded by counts as well as bytes, and a poll's runs off the main actor and stops
    when cancelled (#105): at most `maxPollLines` (20,000) lines of a poll, none over 1 MiB, decoded and stored in
    batches of at most 500 messages, ending at the one that passes 512 KB, while the download is paused once
    256 KB waits (what was already on its way still arrives) (#114); at most 256 KB and
    64 lines of a poll by id, up to the first match; and at most 20 tags and 8 actions of a message, bad ones
    counted, with an action of over 100 headers or extras dropped. Enforced:
    `Pondping/Networking/NtfyClient.swift` `decodePoll`, `pollBatchMessages`, `pollBatchBytes`, `firstMessage`, `visitLines`, `messageBodyLimit`;
    `Pondping/Networking/BoundedRead.swift` `withBoundedChunks`, `pauseAt`;
    `Pondping/Networking/NtfyMessage.swift` `TagList`, `ActionList`, `maxFields`.
- sinks: SwiftData upserts, deletes and read marks; `PUT` clear, `DELETE` and `POST` publish to the server.

### S2 Push payload, Notification Service Extension and loudness
- paths: `PondpingNotificationService/**`, `Pondping/Push/PushPayload.swift`, `Pondping/Push/PushHandler.swift`, `Pondping/Push/AlertedMessages.swift`, `Pondping/Push/PushNotificationContent.swift`, `Pondping/Push/CriticalAlerts.swift`, `Pondping/Push/RelayTargets.swift`, `Pondping/Push/NotificationActions.swift`, `Pondping/Push/PushCheckNotice.swift`, `Pondping/Push/ExtensionPreferences.swift`, `Pondping/Push/ExtensionMemory.swift`, `Pondping/Push/NotificationRouter.swift`, `Pondping/Push/DeliveredNotifications.swift`, `Pondping/Push/StoreChangeSignal.swift`
- reached by: P3, P5, P1
- input: APNs `userInfo`; the message the server returns for the poll ID; its priority and `apple` options
- invariants:
  - I7 A payload is used only if `hash` is 64 lowercase hex and `poll_id` is 12 characters of `[A-Za-z0-9]`;
    otherwise the notification is left as sent. Enforced: `Pondping/Push/PushPayload.swift`
    `PushPayload.init?(userInfo:)`; `PondpingNotificationService/NotificationService.swift` `didReceive`.
  - I8 The NSE fetches only from the stored server of the subscription whose topic hash matches, with the stored
    topic; nothing in the payload names a host. Enforced: `Pondping/Push/PushHandler.swift` `handle(_:)`,
    `Pondping/Push/RelayTargets.swift` `target(for:)`; `Pondping/Networking/NtfyClient.swift` `followsRedirect`
    (#69).
  - I9 Only a fetched `message` event with the requested ID is stored and shown. Enforced:
    `Pondping/Networking/NtfyClient.swift` `message(id:topic:)`, `Pondping/Push/PushHandler.swift` `handle(_:)`.
  - I10 A notification is critical only with the build flag, the reader's per-topic opt-in, the topic unmuted,
    the system setting enabled, the publisher asking (`apple.critical`, else priority 5), and the message unread and
    not alerted before on this device; volume is clamped to (0, 1]. The mute state and the opt-in are read after the
    fetch, and an alert record that can't be read, written or locked means not critical (#106). Forgetting means not
    critical too: a message at or before its topic's forgotten-through time that isn't on the topic's list may have
    alerted or been read. That time moves up, before anything is deleted, when the list drops an entry, the cap trims a
    row or drops a tombstone, the server deletes a message in the second it was sent, a version from the same second
    replaces a read message, or the reader removes the topic, whose record is kept for 30 days under a hash of its
    server's origin and its name (#119). Enforced:
    `Pondping/Push/CriticalAlerts.swift` `volume(priority:apple:subscriptionID:isMuted:isFirstAlert:gate:)`,
    `publisherAsks`; `Pondping/Push/AlertedMessages.swift` `claim`, `forget`, `hasForgotten`, `removeExpired`,
    `locked`, `topicKey`; `Pondping/Persistence/SwiftDataStore.swift` `recordForgotten`, `recordRemoval`,
    `newestSent`; `scripts/check-decisions.sh`; `Pondping/Push/PushHandler.swift` `handle(_:)`;
    `PondpingNotificationService/NotificationService.swift` `criticalAlertGate`.
  - I11 A muted topic, priority 1-2, or a message already read or among the last 1,000 that sounded in its topic, is
    passive and silent; only priority 4-5 is time-sensitive. Other topics and silent messages don't use up those
    1,000. A message the record has forgotten can sound again at its priority's level, which is accepted: it could be
    a real one that arrived very late (#119). For a muted topic or such a message, that includes the
    relay's generic text when the fetch fails or time runs out (#106); for priority 1-2, once the message is stored
    (#138), and not where every critical-alert gate but the publisher's passes, because the publisher may have
    flagged it and the flag isn't stored. A made-up poll ID on an unmuted topic still
    sounds the generic text, which is accepted. Enforced: `Pondping/Push/PushNotificationContent.swift`
    `level(priority:isMuted:isRepeat:)`, `quieten`; `Pondping/Push/AlertedMessages.swift` `claim`, `contains`;
    `Pondping/Push/PushHandler.swift` `quietenGenericIfNeeded`.
  - I12 Notifications offer at most three `view` actions plus Mark as Read, never an `http` action. Messages share
    a set of buttons only when their labels are the same, whatever characters a label holds (#107). Enforced:
    `Pondping/Push/NotificationActions.swift` `viewActions`, `maxViewActions`, `categoryIdentifier`.
  - I13 The NSE uses an ephemeral session with 15 s request and 20 s resource timeouts. Enforced:
    `PondpingNotificationService/NotificationService.swift` `makeSession`; pinned by
    `scripts/check-threat-model.sh`, since unit tests can't reach the extension's target.
- sinks: store upsert, badge, notification title, body, sound and interruption level, notification categories.

### S3 Attachments
- paths: `Pondping/Attachments/*.swift`, `Pondping/Push/PushAttachmentLoader.swift`, `Pondping/Features/Messages/AttachmentView.swift`
- reached by: P1, P5, P4
- input: attachment URL, name, MIME type, size, expiry; response status, redirects, length and bytes
- invariants:
  - I14 Automatic downloads skip an attachment unless it is ntfy's file route (`/file/<one segment>`, no query,
    fragment or userinfo) on the subscription's server's scheme, host and port; anything else downloads only on
    the reader's tap (#68). Enforced: `Pondping/Attachments/AttachmentPolicy.swift`
    `AttachmentPolicy.decide`, `AttachmentOrigin.of`.
  - I15 Credentials are attached only when the attachment is ntfy's file route on the server's origin (#68). A
    redirect to another origin is refused with credentials and for every automatic download; only a tap without
    credentials follows one (#50). The app's attachment session keeps no cookie store, cache (#82) or
    credential storage (#97). Every attachment request sends a fixed `Accept-Language`, so a host outside the
    reader's server isn't told the device's languages (#126). Enforced:
    `Pondping/Attachments/AttachmentDownloader.swift` `attempt`;
    `Pondping/Push/PushAttachmentLoader.swift` `load`; `Pondping/Attachments/AttachmentFetcher.swift`
    `redirectPolicy`, `sharedSession`, `acceptLanguage`; `Pondping/Networking/SameOriginRedirect.swift`.
  - I15a Two addresses are the same origin only through `WebOrigin`, which needs all three parts to be clear: `http`
    or `https`; a host of at most 253 characters with no empty label and no escape but an IPv6 zone's; and a port
    from 1 to 65535, or none. A host in brackets must parse as an IPv6 address of at most 45 characters, and only a
    link-local one (`fe80::/10`) may have a zone, of at most 15 characters (#137). An address with an unclear part matches nothing, itself included. Attachments,
    redirects, a reported `base_url`, ntfy.sh and Add Server's sign-in all compare this way (#121). Enforced:
    `Pondping/Networking/WebOrigin.swift` `WebOrigin.init`, `isSame`, `isUpgraded`, `isNtfySH`;
    `Pondping/Attachments/AttachmentPolicy.swift` `AttachmentOrigin.of`;
    `Pondping/Networking/SameOriginRedirect.swift` `allows`; `Pondping/Networking/NtfyServer.swift`
    `hasSameOrigin`; `Pondping/Features/Subscriptions/AddServerForm.swift` `use`;
    `scripts/check-origin-rules.sh` (run by scripts/run-tests.sh before every unit run) fails on a port read or a
    host compared anywhere else without an `// origin-rule:` reason.
  - I16 Only `http`/`https` attachment URLs are fetched, and the size cap is checked against `Content-Length` and
    again while streaming to disk in 256 KB chunks; the NSE's cap is never above its own `sizeLimit`. Enforced:
    `Pondping/Attachments/AttachmentDownloader.swift` `attempt` (the scheme, a tap included);
    `Pondping/Push/PushAttachmentLoader.swift` `load` (the scheme), `decide`;
    `Pondping/Attachments/AttachmentFetcher.swift` `fetch` (the cap).
  - I16a An automatic download, in the app and the extension, is skipped unless its declared size (or one byte
    when none is declared) fits under `AttachmentStorage.totalLimit` for `Attachments/` and above
    `AttachmentStorage.freeSpaceFloor` on the volume, and its cap is lowered to the room left; only a tap
    overrides it (#71). Nor does one start for a topic whose folder holds more than
    `AttachmentStorage.topicLimit`, half of the total (#126). The cap of an automatic download under way counts as
    used, for its topic too, so downloads side by side don't count on the same room, in the app (#114) and among
    the pushes of one extension process (#126). The app and the extension don't see each other's downloads under
    way. Enforced: `Pondping/Attachments/AttachmentPolicy.swift` `AttachmentPolicy.decide`,
    `AttachmentStorage`; `Pondping/Attachments/AttachmentDownloader.swift` `automaticDecision`, `startSweeps`;
    `Pondping/Push/PushAttachmentLoader.swift` `load`, `AttachmentReservations`.
  - I16b An attachment image is decoded only when its header gives a width × height × bytes per channel
    (1, 2 or 4, from the header's depth; 4 when there is none) of at most `AttachmentImageLimits.maxPixels`
    (64 million), and one decode runs at a time (#74, #87). One whose view has gone is skipped, and a file isn't
    put on a notification if any image in it is over the limit, or it holds more than
    `AttachmentImageLimits.maxNotificationImages` (#105, #126). A GIF's images are counted without ImageIO, whose first
    read costs memory for each one (#131). Enforced:
    `Pondping/Attachments/AttachmentImageLimits.swift` `AttachmentImageLimits.isRefused`, `isRefusedForNotification`,
    `hasMoreGIFFrames`, `pixelCount`, `bytesPerChannel`, `decodeWeight`; `Pondping/Features/Messages/AttachmentView.swift`
    `AttachmentImageCache.image`, `decodeQueue`; `Pondping/Push/PushAttachmentLoader.swift` `attach`.
  - I16c An attachment file outside `Attachments/`, or one no message points to, doesn't stay (#101): a download's
    temporary file is deleted unless it was installed, and a notification image's copy unless the notification took
    it; what a killed process left goes when the app next launches or the extension next starts on a push (files
    over five minutes old there; not a launch whose store didn't open, G7); and an update that replaces or drops an
    attachment deletes the old file. Enforced:
    `Pondping/Attachments/AttachmentTemporaryFiles.swift` `withCopy`, `removeLeftovers`;
    `Pondping/Attachments/AttachmentDownloader.swift` `attempt`, `removeOrphans`, `removeFiles`;
    `Pondping/Push/PushAttachmentLoader.swift` `load`, `attach`;
    `PondpingNotificationService/NotificationService.swift` `rewrite`;
    `Pondping/Persistence/Snapshots.swift` `Message.apply`; `Pondping/Persistence/SwiftDataStore.swift` `upsert`;
    `Pondping/Sync/SyncEngine.swift` `apply`; `Pondping/Push/PushHandler.swift` `handle`.
  - I16d The extension, like the app, doesn't download an attachment that is past the reader's attachment
    retention, so a replayed or late push can't bring a removed file back (#101). Enforced:
    `Pondping/Push/PushAttachmentLoader.swift` `load`, `decide`; `Pondping/Push/ExtensionPreferences.swift`
    `attachmentRetentionRules`; `Pondping/Persistence/Retention.swift` `attachmentHasAgedOut`.
  - I16e The app deletes attachment files, sweeps for orphans and measures the folder off the main actor, and
    deleting a file doesn't list its topic's folder (#105). Enforced:
    `Pondping/Attachments/AttachmentFiles.swift` `removeOffMain`, `sweepOrphans`, `measureStorage`,
    `sizeBySubscription`, `removeFolderIfEmpty`; `Pondping/Attachments/AttachmentDownloader.swift` `removeFiles`,
    `removeOrphans`.
  - I16f The extension tries a message's attachment on one push only, so posting its poll ID to the relay again
    doesn't download it again, whether or not the message can sound (#126). The record is each topic's last 1,000
    such messages; when it can't be read or written, the push downloads. The app's own sweep isn't affected.
    Enforced: `Pondping/Push/AlertedMessages.swift` `claimAttachment`; `Pondping/Push/PushHandler.swift` `handle`;
    `Pondping/Push/PushAttachmentLoader.swift` `load`; `PondpingNotificationService/NotificationService.swift`
    `rewrite`.
  - I17 A file's path is built from the sanitised message ID and file name, and a stored relative path with an
    empty, `.` or `..` segment resolves to nothing. A name is kept within what the file system installs, in length and
    in combining marks, so no accepted name fails to save (#126). Files get `completeUntilFirstUserAuthentication` protection and
    are excluded from backup. Enforced: `Pondping/Attachments/AttachmentFiles.swift` `relativePath`,
    `safeFileName`, `sanitized`, `url(for:)`, `install`.
  - I17a Opening an attachment in Quick Look sends nothing off the device: an HTML or SVG file's remote
    subresources and scripts aren't loaded. This is the OS's behaviour, checked on iOS and macOS 27.3
    inside the app (#53, `docs/notes/32-quick-look-remote-loads.md`); `qlmanage` outside the app does fetch.
    Enforced: the system Quick Look (no app code, no automated test); `Pondping/Features/Messages/AttachmentView.swift`
    `quickLookPreview`.
- sinks: network fetches, file writes in the App Group container, image decoding and Quick Look for previews.

### S4 Message rendering, links and actions
- paths: `Pondping/Features/Messages/*.swift`, `Pondping/App/ExternalURL.swift`, `Pondping/App/AppEnvironment.swift`, `Pondping/App/AppCommands.swift`, `Pondping/Features/MenuBar/*.swift`
- reached by: P1
- input: markdown and plain bodies, titles (also shown in the macOS menu bar extra), `click` URL, `actions`
- invariants:
  - I18 Markdown images are never fetched: an image run becomes a link to its URL. Enforced:
    `Pondping/Features/Messages/MarkdownDocument.swift` `neutraliseImage`.
  - I18a A markdown body that could open a quote or a list past column `MarkdownDocument.maxContainerColumns` (40)
    of any line, the marker included, is shown as plain text without a parse, so the parser never nests one more
    than 40 components deep (20 lists, or 40 quotes), on one line or over many (#120). The rendered block tree is
    at most `MarkdownDocument.maxDepth` (32) levels deep (#74). Enforced:
    `Pondping/Features/Messages/MarkdownDocument.swift` `containerColumns`, `cappedPath`.
  - I18b A markdown body whose tables could need more than `MarkdownDocument.maxTableCells` (10,000) cells,
    counting the ones the parser adds to short rows, is shown as plain text without a parse (#104). Enforced:
    `Pondping/Features/Messages/MarkdownDocument.swift` `tablesTooLarge`.
  - I18c A list row reads at most the first `MessageRow.previewBytes` (1 KB) of a body, and rows, the message
    list's and the menu bar extra's, are built off the main actor (#104, #120). On the Mac each text offers at
    most `LinkAccessibilityActions.maxLinks` (50) of its links as accessibility actions (#120). The detail draws at most `MarkdownDocument.maxDrawnTexts` (1,000) blocks, cells
    and list markers, and shows a body with more as one plain paragraph (#104). It offers a body's first
    `MarkdownDocument.maxLinks` (1,000) links, and shows the rest as plain words (#132). Enforced:
    `Pondping/Features/Messages/MessageText.swift` `previewBytes`, `rows`;
    `Pondping/Features/Messages/MessageListModel.swift` `rowCache`; `Pondping/Features/MenuBar/MenuBarModel.swift`
    `rowCache`; `scripts/check-decisions.sh`; `Pondping/Features/Messages/LinkAccessibilityActions.swift`
    `offered`; `Pondping/Features/Messages/MarkdownDocument.swift` `drawnBlocks`, `drawable`, `limitingLinks`;
    `Pondping/Features/Messages/AlignedText.swift` `plainBlocks`.
  - I18d A markdown attachment is drawn only on the reader's tap, and only up to `AttachmentMarkdown.maxBytes`
    (64 KB), read no further than that and parsed off the main actor under I18 to I18c's limits. A longer one
    opens in Quick Look (I17a) (#147). Enforced: `Pondping/Features/Messages/AttachmentTextView.swift` `blocks`,
    `maxBytes`.
  - I19 An `http` action is sent only after the reader confirms it, only to a URL with a clear `WebOrigin`
    (I15a), on an ephemeral session without the reader's credentials and with no cookie store, cache (#73) or
    credential storage (#97), and a redirect is followed only on the confirmed scheme, host and port (#50). The
    confirmation and the request come from one checked value: it shows the method (one of GET, HEAD, POST, PUT,
    PATCH, DELETE and OPTIONS, #95), the origin as `WebOrigin.shown` gives it (G5), and the path and query as sent,
    percent-escaped, on one line of at most 64 characters, cut in the middle with `…`. The publisher's headers and
    body aren't shown. Each header value is sent as its UTF-8 bytes, with spaces and tabs left off both ends, and is
    never cut short (#130). The confirmation is the app's own sheet: the path and the action's label, then the
    destination, then Send Request, which isn't pinned, isn't the default button and has nothing between it and
    the destination, so the destination's end is on screen whenever the button can be tapped, and a press that
    moves the sheet doesn't send. On the Mac a click that starts before the sheet has settled and the reader's
    double-click interval has passed doesn't send either; iOS drops those touches itself (#129). The whole action is refused, with no button, for any other method, a header name that isn't
    an HTTP token, two names that differ only in case, a value holding a control byte other than a tab (CR, LF and
    NUL, #122; the rest and DEL, whose header HTTP/2 would leave out, #130), a `Host`,
    `Content-Length`, `Transfer-Encoding` or `Connection` header (#122), a `Keep-Alive` or `Proxy-Connection`
    header, which HTTP/2 would leave out (#133), or a method override header by a known
    name, `X-HTTP-Method-Override`, `X-HTTP-Method` or `X-Method-Override`, in any case and with any other mark
    in place of a hyphen (#129), or, matched the same way, a header that replaces the path or the host,
    `X-Original-URL`, `X-Rewrite-URL` or `X-Forwarded-Host` (#138). **Known names only:** a server that takes
    another method, path or host from a header by another name, from a `_method` field in the body (as Rails does for a form) or from the query can still do
    something other than the confirmed `POST` says. Enforced:
    `Pondping/Features/Messages/MessageDetailView.swift`
    `perform` (`pendingHTTPAction`), `sendHTTPAction`, `actionSession`, `followsActionRedirect`;
    `Pondping/Networking/BoundedRead.swift` `boundedData`; `Pondping/Features/Messages/MessageText.swift`
    `HTTPActionRequest.init`, `allows`, `refusedHeaders`, `asAServerMayReadIt`, `destination`, `shownPath`,
    `urlRequest`, `asSent`;
    `Pondping/Features/Messages/HTTPActionSheet.swift` `HTTPActionSheet`, `ArrivingClicksIgnored`;
    `scripts/check-threat-model.sh` fails on a `sendHTTPAction` call without a `// tap-rule:` reason.
  - I20 `view` and `click` URLs (any scheme, by design: a tap is the reader's
    consent, as in ntfy's own clients) open through the system only on a reader's tap, and a notification's
    view action is looked up in the stored message by index. Enforced: `Pondping/Features/Messages/MessageDetailView.swift`
    `perform`, `linkButton`; `Pondping/App/AppEnvironment.swift` `handle(_:)`; `Pondping/App/ExternalURL.swift` `open`;
    `scripts/check-threat-model.sh` fails on a call that opens a URL without a `// tap-rule:` reason.
- sinks: `openURL` / `NSWorkspace.open`, `URLSession` requests to publisher-chosen hosts, clipboard.

### S5 Links, onboarding and subscribing
- paths: `Pondping/Networking/NtfyLink.swift`, `Pondping/Features/Subscriptions/*.swift`, `Pondping/Features/Onboarding/*.swift`, `Pondping/App/RootView.swift`, `Pondping-Info.plist`
- reached by: P2, P6, P7
- input: `ntfy://`, `https://` or `http://` URL or pasted text
- invariants:
  - I21 A link parses locally to one server and exactly one valid, non-reserved topic; only `ntfy`, `https` and
    `http`, with no user info or fragment; its display name is put on one line and cut to 128 characters and
    1,024 Unicode scalars (#86). Enforced: `Pondping/Networking/NtfyLink.swift` `NtfyLink.init(parsing:)`;
    `Pondping/Networking/UntrustedText.swift` `ForeignName`.
  - I22 Opening a link only records `linkRequest`; nothing is added or contacted until the reader taps. On the Mac
    Subscribe, Add and Test Connection take no click that starts before the sheet has settled and the reader's
    double-click interval has passed, so the double click that opened the link isn't that tap; iOS drops those
    touches itself (#135). The same goes for Subscribe on the import step that follows Add (#138). Enforced:
    `Pondping/App/AppEnvironment.swift` `openLink`; `Pondping/App/RootView.swift` (`onOpenURL`);
    `Pondping/Features/Messages/HTTPActionSheet.swift` `ignoresArrivingClicks`, `ArrivingClicksIgnored`;
    `Pondping/Features/Subscriptions/SubscribeView.swift` `form`;
    `Pondping/Features/Subscriptions/AddServerView.swift` `body`;
    `Pondping/Features/Subscriptions/ImportTopicsView.swift` `ignoresArrivingClicks`.
  - I28 Topics from the server's account (`GET /v1/account`) are offered only when their `base_url` has the
    added address's scheme, host and port; at most 500 entries are read, each topic passes I2, a display name
    is cut to 128 characters, nothing in an entry creates a server or chooses a host, and none is subscribed
    without the reader's tap (#79), which on the Mac can't be the second click of a double click on Add (#138). A name from a link or an account names only a topic that the subscribe or
    import adds, never one already there (#127). Enforced: `Pondping/Networking/NtfyServer.swift` `NtfyAccount.topics(on:)`,
    `NtfyAccount.init(from:)`, `ForeignName`; `Pondping/Features/Subscriptions/SubscriptionManager.swift`
    `accountImport`, `importTopics`, `subscribe`; `Pondping/Persistence/SwiftDataStore.swift` `addSubscription`;
    `Pondping/Features/Subscriptions/ImportTopicsView.swift` `ignoresArrivingClicks`.
- sinks: server and subscription creation, the requests Test, Add and Subscribe make.

### S6 Credentials, shared container and platform boundary
- paths: `Pondping/Networking/NtfyCredentialStore.swift`, `Pondping.entitlements`, `PondpingNotificationService.entitlements`, `PondpingNotificationService-Info.plist`, `PondpingNotificationService-Info-macOS.plist`, `Pondping.xcodeproj/project.xcproj`, `Pondping/App/UITestFixture.swift`, `Pondping/App/LoginItem.swift`, `Pondping/Features/Settings/SettingsStoring.swift`
- reached by: P6, P7
- input: credentials typed by the reader; launch arguments (UI-test hooks); saved preferences
- invariants:
  - I23 Credentials live only in the data-protection Keychain, in the shared access group, keyed by the normalised
    server address, added as `AfterFirstUnlockThisDeviceOnly`; ntfy requests use a session with no cookie store,
    cache or credential storage (#97). Enforced: `Pondping/Networking/NtfyCredentialStore.swift`
    `KeychainCredentialStore.baseQuery`, `save`; `Pondping/Networking/NtfyClient.swift` `sharedSession`;
    `Pondping/Networking/PrivateSession.swift` `keepingNothing`.
  - I24 Credentials are loaded only for the server being contacted, and not at all when its auth kind is none.
    Enforced: `Pondping/Push/PushHandler.swift` `handle(_:)`; `Pondping/Attachments/AttachmentDownloader.swift` `attempt`.
  - I25 Both targets build sandboxed with the hardened runtime; ATS is relaxed only for local networking,
    which on OS 27 means private, link-local and loopback addresses, bare names and `.local`, never a public IP
    literal (#51, `docs/notes/31-ats-local-networking.md`).
    Enforced: `Pondping.xcodeproj/project.xcproj` (`ENABLE_APP_SANDBOX`, `ENABLE_HARDENED_RUNTIME`);
    `Pondping-Info.plist` (`NSAllowsLocalNetworking`); pinned by `PondpingTests/AppTransportSecurityTests.swift`
    and, for the build settings, `scripts/check-threat-model.sh`.
  - I29 Settings and the critical-alert opt-ins are read only from the preferences domain they
    were saved in (the app's own or the App Group's), so a launch argument or the account's global preferences
    can't set or override one (#107). Enforced: `Pondping/Features/Settings/SettingsStoring.swift`
    `UserDefaultsSettingsStore`, `saved`.
- sinks: Keychain reads and writes.

### S7 Relay registration and push health check
- paths: `Pondping/Push/RelayClient.swift`, `Pondping/Push/PushRegistrar.swift`, `Pondping/Push/RelayRecords.swift`, `Pondping/Push/PushHealthCheck.swift`, `Pondping/Push/RelayTargets.swift`, `Pondping/Features/Settings/*.swift`
- reached by: P3, P7
- input: relay responses (status, `Retry-After`); the relay URL the reader sets in Settings
- invariants:
  - I26 A registration body carries only `{token, platform, env, hashes}`, and its only identifying header is
    `User-Agent: Pondping/<version>` (owner review, #67); hashes are `sha256(baseURL/topic)` of
    unmuted topics on servers that use the relay and are not ntfy.sh, at most 200. Enforced:
    `Pondping/Push/RelayClient.swift` `RelayRegistration`, `send`, `acceptLanguage` (#73: a fixed
    `Accept-Language` keeps CFNetwork's device languages off the relay); `Pondping/Push/RelayTargets.swift`
    `init`, `hashes`;
    `Pondping/Networking/NtfyServer.swift` `NtfyTopicHash.hash`, `isNtfySH` (#85: ntfy.sh by host, in any
    spelling).
  - I26a A `DELETE` to a relay carries only a device token that relay was already sent in a `PUT`; a relay
    never sent one gets no `DELETE` (#102). The tokens a relay was sent are saved in its own record before the
    `PUT` goes out, in the app's own preferences. Moves in any order, a new token or a relaunch don't lose them
    (#125): the relay in use's stay while it's in use, an old relay's until its `DELETE` is settled or 60 days
    pass, seen twice a day apart in case the clock is wrong. At most 8 old relays are kept, with 4 tokens each.
    Enforced: `Pondping/Push/RelayRecords.swift` `RelayRecord`, `settle`, `willRegister`, `importOldFormat`,
    `isSameRelay`; `Pondping/Push/PushRegistrar.swift` `nextUnregister`, `register`.
  - I26b A change to the topics that the relay in use hasn't accepted, a removal above all, is sent by the next
    launch, return to the front or background refresh, also after the process ended (#125). Only a launch sends
    before the end of a capacity wait (#37). One the relay called a bug isn't owed (#102): the next launch
    sends it, a background one included, and so does a refresh with no success in 7 days. A launch whose store didn't
    open sends no registration at all (G7). Enforced:
    `Pondping/Push/PushRegistrar.swift` `needsRegistration`, `retryIfDue`; `Pondping/Push/RelayRecords.swift`
    `isSendOwed`, `willRegister`.
  - I27 Relay requests use an ephemeral session with no cookies, cache or credential storage (#97), to an `http`/`https` URL with no
    user info, query or fragment. Enforced: `Pondping/Push/RelayClient.swift` `session`, `normalizedURL`.
- sinks: `PUT` and `DELETE /v1/registrations` on the relay.

## Global invariants
- G1 Log lines mark as `.public` only enumerated outcomes, event kinds and memory figures; message content,
  topics, hashes, URLs and credentials are never public. Enforced:
  `PondpingNotificationService/NotificationService.swift` `rewrite`; `Pondping/Push/NotificationRouter.swift`;
  `Pondping/Push/ExtensionMemory.swift`; `scripts/check-threat-model.sh` fails on any `.public`, `%{public}`,
  `print`, `NSLog`, `dump` or `os_log` without a `// log-rule:` saying what the value is.
- G2 The project has no package dependencies. Enforced: `Pondping.xcodeproj/project.xcproj` (no package
  references); `scripts/check-threat-model.sh` fails on any mention of a package there, or a Package.swift
  or Package.resolved in the repository.
- G3 A topic keeps about its newest 10,000 messages whatever its retention, oldest read ones going first, then
  oldest unread ones; sync trims after each write and every prune trims every topic. Search fetches in chunks and
  stops at its limit (#52). Mark All as Read marks each topic in pages of light rows (#83). The attachment
  download queue is read in pages of id, time and attachment fields only (#82). Each stored message keeps at most `StoredMessageLimits` of every field, and a
  message whose id or sequence id is over 64 bytes isn't stored (#71). The cap's trims leave no tombstones,
  and a topic keeps at most 10,000 tombstones without a queued server delete, the oldest going first (#84). While the
  alert record can't be written, both wait (#119).
  A topic keeps at most 10,000 queued read clears, the oldest going first, and a prune clears aged-out
  attachments in pages (#105).
  A prune also deletes messages, queued clears and tombstones whose topic is gone (#103). What the app remembers in
  memory about a failed or waiting attachment download goes when its message does (#126).
  Enforced:
  `Pondping/Persistence/SwiftDataStore.swift` `trim`, `trimRows`, `prune`, `deleteOrphans`, `messages(matching:)`, `upsert`,
  `messagesAwaitingAttachment`, `tombstonesPerTopic`, `dropTombstonesOverLimit`, `markAllRead`, `dropClearsOverLimit`, `clearAgedOutPaths`;
  `Pondping/Attachments/AttachmentDownloader.swift` `sweep`,
  `forgetGoneMessages`, `forgetIfGone`;
  `Pondping/Sync/SyncEngine.swift` `apply`; `Pondping/Persistence/Retention.swift`
  `RetentionRules.defaultMessagesPerTopic`; `Pondping/Persistence/Snapshots.swift` `Message.apply`,
  `StoredMessageLimits`.
- G4 Every value from the network is treated as hostile (#54): a body kept in memory is read through
  `URLSession.boundedData`, a poll through `URLSession.withBoundedChunks` with the same limits (#114),
  and only the stream and attachment downloads read unbuffered, each with its own cap;
  a network number becomes an integer or a `Duration` only through a checked conversion that clamps or drops
  NaN, infinity and out-of-range values; a request carrying credentials or confirmed by the reader follows
  redirects only on its own origin; and a server-reported address decides nothing unless it matches the added
  origin. Enforced: `Pondping/Networking/BoundedRead.swift`, `Pondping/Networking/NetworkNumbers.swift`,
  `Pondping/Networking/SameOriginRedirect.swift`, `Pondping/Networking/NtfyServer.swift` `acceptedBaseURL`,
  `Pondping/Networking/NtfyClient.swift` `followsRedirect` (#55);
  `scripts/check-network-rules.sh` (run by scripts/run-tests.sh before every unit run) fails on any other
  URLSession read, `Data(contentsOf:)` or non-literal `Duration` without a `// network-rule:` reason;
  `PondpingTests/HostileServerTests.swift` and the tests it points to pin each case (#55).
- G5 A short name somebody else chose is a `ForeignName`, which is made only by cleaning: one line, without
  control characters or the ones that reorder the text around it (U+202A–202E, U+2066–2069), and at most 128
  characters (256 for a file's name) and 1,024 Unicode scalars (#93, #115). A message's title, body and tags
  aren't names (N11). Where a URL goes is shown only by `WebOrigin.shown` or `URL.shownDestination`: `http` and the
  port when they aren't the usual ones, the host with its percent escapes, an international name in its `xn--`
  form, and only the last 40 characters of a longer host name, so its end is always there (#98, #121). An IPv6
  address is shown whole, because its beginning says whose it is; one in brackets that's no clear origin is cut
  only after the longest an address can be (#137). Where an
  address can wrap, the app may draw an invisible break before the port, so the port stays whole, and never
  anywhere else (#134). The `http` confirmation shows where it goes below the path and the action's label and
  directly above Send Request (#115, #122).
  Add Server says where a link's address goes above the sign-in fields, and a typed one's when the field might
  not show it (#121). A server's own address is in its `xn--` form in lists too (#118). A server's
  reported `base_url` is shown only as a parsed address, accepted or not (#98, #121), and a relay's error only as a
  short code (#98).
  Enforced: `Pondping/Networking/UntrustedText.swift` `ForeignName`;
  `Pondping/Networking/WebOrigin.swift` `shown`, `shownAddress`, `shownDestination`, `maxShownHost`,
  `maxShownIPv6Host`,
  `breakingBeforePort`;
  `Pondping/Features/Subscriptions/AddServerForm.swift` `destination`;
  `Pondping/Features/Subscriptions/AddServerView.swift` `destination`;
  `Pondping/Persistence/Snapshots.swift` `AttachmentSnapshot`, `customDisplayName`;
  `Pondping/Networking/NtfyMessage.swift` `NtfyAction`, `NtfyAttachment`;
  `Pondping/Networking/NtfyServer.swift` `ForeignName`, `displayName`; `Pondping/Networking/NtfyLink.swift` `ForeignName`;
  `Pondping/Features/Messages/MessageText.swift` `destination`;
  `Pondping/Features/Messages/HTTPActionSheet.swift` `destination`;
  `Pondping/Attachments/AttachmentPolicy.swift` `shownDestination`; `scripts/check-decisions.sh`;
  `scripts/check-origin-rules.sh`;
  `Pondping/Features/Subscriptions/SubscriptionManager.swift` `pushWarning`; `Pondping/Push/RelayClient.swift`
  `errorCode`.
- G6 No fetch from the store loads a number of rows that a server decides (#117): it has a limit, goes through
  `ModelContext.forEachPage` in pages of 1,000 (200 for a lookup by sequence), or says why it's bounded. What's
  kept from the pages is bounded too: one row a sequence, or only the columns needed, and a lookup by sequence
  is paged however many rows share one (#124). Work that stops part way leaves each page complete, and a list of
  files to keep is whole or an error. A search stops when its task is cancelled, and lets other store work run
  between its chunks. Enforced:
  `Pondping/Persistence/PagedFetch.swift` `forEachPage`; `Pondping/Persistence/SwiftDataStore.swift`
  `attachmentLocalPaths`, `clearAttachmentLocalPaths`, `removeAllPendingDeletes`, `attachmentPaths`,
  `forEachRow`, `readStates`, `messages(matching:)`;
  `Pondping/Persistence/Snapshots.swift` `MessageQuery`; `scripts/check-fetch-rules.sh` (run by
  scripts/run-tests.sh before every unit run) fails on a `FetchDescriptor` without a limit, the helper or a
  `// fetch-rule:` reason, and on a reason that says "normally" or "usually".
- G7 A launch whose store didn't open removes nothing on the strength of its empty stand-in, and the reader is told.
  Attachment files go to a scratch folder, so the App Group's aren't swept; critical-alert opt-ins, the saved
  reading position, the missed-message notices and push check results are left as they are; the relay gets no `PUT`
  (an old relay's `DELETE` still goes); and the badge and delivered notifications aren't touched (#127). Enforced:
  `Pondping/App/AppEnvironment.swift` `startupFailure`, `fallbackAttachmentRoot`, `criticalAlertTopicsToKeep`;
  `Pondping/Features/Settings/SettingsStoring.swift` `ReadOnlySettingsStore`; `Pondping/Push/PushRegistrar.swift`
  `leavesRegistrationAlone`.
