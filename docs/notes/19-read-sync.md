# Read sync across devices (#28)

These decisions were made on 2026-12-01. Before this, reading a message on the iPhone left it
unread on the Mac and in the ntfy web UI.

## What's there

| File | Contents |
|------|----------|
| `Persistence/Models.swift` | `PendingClear`, `PondpingSchemaV2`, and the first stage in `PondpingMigrationPlan` (lightweight, V1 → V2) |
| `Persistence/SwiftDataStore.swift` | Queues clears in `setRead` and `markAllRead`, drops them on unread, on an update and on unsubscribe, plus `pendingClears(limit:)`, `removePendingClears(_:)` and `removeAllPendingClears()` |
| `Networking/NtfyClient.swift` | `clear(topic:sequenceID:)`, which is `PUT <base>/<topic>/<seq>/clear`. It's also on `NtfyAPI` |
| `Sync/OutboxSender.swift` | Drains the queue (`OutboxSender.readSync`; it was `ReadSyncSender` until #42 made it generic for server deletes, `25-delete-messages.md`) |
| `Features/Settings/AppSettings.swift`, `SettingsView.swift` | `syncsReadState`, shown in the Reading section as "Sync Read Status with Server" |
| `App/AppEnvironment.swift`, `App/RootView.swift` | Where the sender is built and what triggers it |

## How ntfy does it

ntfy 2.16 added `PUT /<topic>/<sequence_id>/clear`, with the alias `/read`. A `GET` form of it
arrived in 2.25. The call publishes a `message_clear` event for the sequence. The ntfy docs say
the web app and the Android app use it to mark the message read and dismiss its notification.
Pondping already acted on it: `SyncEngine.apply` calls `markRead(sequenceIDs:)` (#6), and #26
then removes the delivered banner. So the only new part was sending it.

These were checked in the server's `server/server.go` on `main`:
- **Write access is required.** The route is wrapped in `authorizeTopicWrite` and
  `limitRequestsWithTopic`, so read-only credentials get a 403.
- **The clear is stored in the message cache**, like any message. A device that was offline
  gets it on its next `since=` poll.
- **It isn't forwarded upstream.** `handleActionMessage` dispatches without the `upstream`
  flag, so the relay never hears of it. That also means no "New message" push appears on
  the other devices.
- **A message published without a sequence id gets `SequenceID = ID`.** Clearing by
  `Message.sequenceID`, which defaults to `ntfyID`, therefore matches plain messages too.

**The web UI doesn't go the other way.** Its `Api.js` has no clear call. `markNotificationRead`
and `markNotificationsRead` in `SubscriptionManager.js` only write to its local IndexedDB. A
read in Pondping reaches the web UI, but a read in the web UI doesn't reach Pondping. That
would need a change in ntfy itself.

## Decisions

**On by default, with a switch.** Eric decided this, because it sends something new off the
device. It goes only to the reader's own ntfy server, which already has every message, and it
carries a sequence id and nothing else. Nothing new reaches the relay, Cloudflare or Apple.
Turning the switch off empties the queue without sending, so turning it back on doesn't
release a backlog of old reads.

**A persistent outbox, not an in-memory queue.** This was also Eric's call. A mark-all can be
hundreds of requests. ntfy's default visitor limit is a burst of 60 and then one every 5 s,
and the device may be offline. `PendingClear` rows survive a quit. That needed schema V2, the
first real migration stage. It's lightweight because V2 only adds an entity, and
`ReadSyncTests.migratesFromV1` opens a V1 file to prove it.

**What queues a clear:**
- `setRead(_, true)`, but only when a row really goes from unread to read. Every
  reader-initiated read goes through it: opening a message, the swipe, the detail's toggle,
  and the notification's Mark as Read.
- `markAllRead`, for every row it marks.

**What doesn't:**
- **`markRead(sequenceIDs:)`, which is a clear from the server.** Echoing it back would bounce
  every read between devices forever.
- **The last-read marker and seen rows.** The marker is a position, not read state (#8).

**What drops one:**
- **Marking the message unread before the clear is sent.** ntfy has no "unclear", so unread
  stays local once the clear has gone. See "Unread after the clear has gone" below for how it
  stays unread.
- **An update (#6) to the sequence.** It's new, unread content, and a clear queued for the old
  content would clear it everywhere.
- **Unsubscribing, or removing the server.**

The outbox is keyed by `(subscriptionID, sequenceID)`. A sequence is what a clear names, and
it survives an update's change of id. The row itself says which clear it is (#123). Clears go
**newest message first**, because those are the ones still in the server's cache and on the reader's other screens.

## Unread after the clear has gone (#34)

Decided on 2026-12-04. Marking a message unread didn't survive a pull-to-refresh once its
clear had been sent. The catch-up polls `since=<newest message id>`, and only `message`
events move that marker. So ntfy's cache hands back every clear published after the newest
message on **every** poll, until a newer message arrives or the cache expires (12 hours by
default). `markRead(sequenceIDs:)` then marked the row read again. The clear could also
reach the device for the first time after the unread, if the reader was quick.

**The reader's later unread wins over an earlier clear.** `setRead(_, false)` now stamps
`readAt` with when the row was marked unread, and `markRead(sequenceIDs:clearedAt:)` skips
an unread row whose stamp is at or after the clear's server time. A clear published
**after** the unread, from this device or any other, still marks it read: that's a newer
read, and the reader's latest action is what should stand.

- **No schema change.** `readAt` was stored but only ever surfaced through
  `MessageSnapshot.readAt`, which still shows nil on an unread row. The column's doc
  comment carries both meanings. A new column would have meant schema V3 and a migration
  stage for one date.
- **Nothing new leaves the device.** The fix only decides how an incoming clear is applied.
- **A clear older than the row's message is skipped too** (#99, `60-sequence-order.md`): it was
  for what the sequence held before an update.
- **It doesn't know whose clear it was**, and doesn't need to. That also covers ntfy's
  Android app's clears, and a clear another Pondping sent before the unread.
- **Relaunch and background refresh** go through the same store and `SyncEngine.apply`,
  so the stamp holds across both.
- **Clock skew.** The clear's time is the server's, in whole seconds, and the stamp is the
  device's. A device clock running behind the server by more than the gap between the
  read and the unread lets a replayed clear through. ntfy's events carry nothing better.
- **Not chosen: moving the catch-up marker past clears and deletes.** It would stop the
  replay, but not a clear first seen after the unread, and `since=<id of a clear>` would
  lean on how ntfy's cache looks up non-message ids. **One exception since #100**, which Eric
  approved on 2026-12-22: a poll that was cut short (`61-sync-marker.md`).

## A clear that marks nothing doesn't reload the panes (#136)

Every read this device sends comes back on the stream as a `message_clear` for a row that's already read.
After a large Mark All as Read, on a server with raised limits, reloading for each one cost the iPad 40% CPU
(`85-performance-sweep.md`). `markRead(clearedAt:subscriptionID:)` now returns whether it marked a row, and
the stream skips the reload when it didn't.

- **Only the reload is skipped.** The clear is applied as before, and the marker, the order of events and the
  outbox gate are untouched. A clear for a message that isn't stored, or was updated or marked unread since,
  marks nothing, so it doesn't reload either.
- **A catch-up still reloads once**, whatever it brought.
- **So a read has to refresh the screen itself**, not count on its clear coming back. All of them do: each
  reloads what it shows, and the badge, the menu bar extra and the outbox follow `sidebar.totalUnread`.
- **Messages and deletes always reload**, even if they changed nothing.

## The sender

`OutboxSender` runs one drain at a time, coalesced with `CoalescedReload`. It reads 50 rows
per batch, and reloads servers and subscriptions for each batch. Responses:

| Response | What happens |
|---|---|
| 2xx | The row goes |
| 401/403 | The row goes, and the topic is skipped **for this launch**. Read-only credentials are the server's choice, not an error to show |
| 403 with code 40303, the terms of service (#145) | Like a 429: the rows stay, and it's tried again. The reader can put that right (`92-terms-of-service.md`) |
| 404/405 | The row goes, and the whole server is skipped for this launch. It's older than 2.16 |
| Another non-retryable 4xx, or an invalid sequence id | The row goes |
| 429, 5xx, 408, `URLError` | That server's rows stay and are skipped for the rest of the drain; once it's done, a retry is scheduled after 30 s, 60 s, 2, 5, then 10 min |

**Skipping the server on a retryable failure** rather than moving to its next row keeps a rate
limit from being hammered. Until #72 the whole drain stopped, so one server's 429 held up every
other server's clears, and a hostile server could keep that up for good. Now only its own rows
wait (`40-outbox-and-cap-ties.md`).

**A clear waits until its topic has been caught up** since the last gap (#123, `79-outbox-gate.md`), like
a server delete. These triggers only ask for a drain:
- The end of a topic's catch-up.
- A change of `sidebar.totalUnread` in `RootView`, which is how every in-app read shows up.
- Coming to the foreground.
- Background refresh.
- The router's `.markRead`, which can be a background launch with no window. Nothing is caught up
  then, so the clear usually goes at the next background refresh or when the app is opened.
- Flipping the setting.

An empty queue costs one fetch.

## Tests

- **`ReadSyncTests`** covers the queue and the sender against `StubNtfyAPI`. The stub now
  records clears and takes a `clearHandler`. The suite has 14 tests, including a V1 → V2
  migration.
- **`SyncEngineTests`** has five #34 tests: an unread outlasting a replayed clear, a
  relaunch and repeated refreshes, a clear first seen after the unread, a clear newer than
  the unread winning, and a clear still reading an untouched message.
- **`SyncEngineTests.clearThatChangedNothing`** (#136) counts the reloads for live clears.
- **`NtfyClientTests`** covers the clear request and its refusals.
- **`AppSettingsTests`** covers the default and the round trip.
- **The Settings UI test** checks that the switch is there and on.
- **A UI-test helper fix.** The longer Reading footer moved where `scrollTo` stops, and in the
  full suite it left Retention's picker under the navigation bar. A tap there opened no menu.
  `UITest.choose` now swipes the row clear of the bar before tapping it. Before the fix, the
  suite failed twice in a row with this change and passed on the base commit.

## Checked by hand

Passed on 2026-12-01, on Eric's server (ntfy 2.16 or later):
1. Marked a message read on the iPhone.
2. The ntfy web UI showed it read.
3. Pondping on the Mac marked it read on its next sync, and its notification left
   Notification Center.

## For later issues

- A skipped topic or server is forgotten at relaunch. If credentials gain write access mid-launch,
  reads keep going unsynced until the next launch.
- If ntfy's web app ever sends clears, the other direction works with no change here.
