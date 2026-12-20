# SwiftData persistence (#4)

These decisions were made on 2026-11-25 while building `Pondping/Persistence/`.

## What's there

| File | Contents |
|------|----------|
| `Persistence/Models.swift` | `Server`, `Subscription`, `Message`, `PondpingSchemaV1`, an empty `PondpingMigrationPlan`, and `PondpingSchema.container(_:)` |
| `Persistence/Stores.swift` | The seam: `SubscriptionStore` and `MessageStore` |
| `Persistence/Snapshots.swift` | Value types the store returns, `MessageID`, `MessageScope`, `MessageQuery`, `UnreadCounts`, `RemovalResult`, and the `NtfyMessage` → `Message` mapping |
| `Persistence/SwiftDataStore.swift` | The actor that implements both protocols |
| `App/AppEnvironment.swift` | Owns the container and the store. Picks the location, falls back to in-memory with `startupFailure` |
| `App/UITestFixture.swift` | The UI-test corpus, behind `-PondpingUITesting -PondpingUITestFixture` |

## Decisions

**Copied from Pondscroll:** a plain `actor` store, not `@ModelActor` (that macro runs on
main, Pondscroll #94, pinned by `StoreThreadingTests`). Also copied: snapshots across the
boundary, a versioned schema with an empty plan from day one, per-subscription
`fetchCount` for unread counts (Pondscroll #89), a mark-all-read cutoff instead of
`.now`, and a fixture decoded through the real `NtfyMessage` path.

**The store's `ModelContext` is created on first use, not in `init`** (#56, ported from
Pondscroll #122). A synchronous actor `init` runs on its caller's thread, and the app and
the tests build the store on the main actor. A context made there is bound to the main
queue, and its first use on the cooperative pool made SwiftData log "Unbinding from the
main queue" (274 times per unit run, and once at app launch). `modelContext` is a
`lazy var`, so it's made on the actor's own executor. `contextWasCreatedOnMainThread`
lets `StoreThreadingTests` pin it. Don't move the context back into `init`.

**Rows refer to each other by id.** `Subscription.serverID` and `Message.subscriptionID` are
UUID columns, not SwiftData relationships, as in Pondscroll. Deletes cascade by hand in
the store. Message uniqueness is `#Unique([\.subscriptionID, \.ntfyID])`, because two
servers can mint the same ntfy id. `MessageID` (subscription and ntfy id) is the identity
everywhere above the store.

**Where the store lives.** `PondpingSchema.Location`:
- `.appGroup` is the app and the NSE. It uses
  `ModelConfiguration("Pondping", groupContainer: .identifier("group.ca.pickysysadmin.Pondping"))`,
  which fails rather than quietly using the app's own sandbox if the entitlement is missing.
- `.inMemory` is the unit-test host and UI tests (`-PondpingUITesting`).
- `.file(url)` is for tests that open two containers on one file.

`cloudKitDatabase: .none` is explicit everywhere. There's no iCloud sync, by decision.

**The `since=` marker is stored on the subscription, not derived from messages.**
`Subscription.newestMessageID` and `newestMessageTime` are what `lastMessageID(for:)`
returns. If the marker were derived from stored rows, a prune that emptied a topic would
make the next poll start from scratch, and the server's cache would hand back messages
that retention had just removed. Within one second, the last message in arrival order
wins. An older message arriving late never moves the marker back.

**`upsert(_:subscriptionID:advancesSyncMarker:)`.** The marker parameter has no default on
purpose. The live stream and a catch-up poll pass `true`. The NSE's single-message fetch
(`poll=1&id=`) **must pass `false`**. If an earlier push was dropped, advancing past it
would make the next catch-up skip that message for good.

**Upsert keeps local state.** Read state and `attachmentLocalPath` survive a re-delivery,
so the app's stream and the NSE can both write the same message without coordinating. A
changed attachment URL clears the local path. `upsert` returns the ids that were new,
so the NSE can tell a new message from one the app already had.

**Only `message` events are stored.** `message_delete` and `message_clear` are still #6's
call. `sequenceID` is always filled (it equals `ntfyID` when the server omits it).

**Base64 bodies.** When `encoding: base64` decodes to valid UTF-8, the text is stored.
Otherwise the raw base64 is kept, so the store doesn't carry the encoding flag.

**Actions** are stored as JSON in the server's own format (`actionsJSON`) and decoded
in the snapshot. Attachment metadata is flattened into optional columns.

**Mark all read** marks unread messages with `time <= cutoff`, with a cutoff for each
topic since #83 (`50-mark-all-read-bounds.md`). It moves each affected
subscription's `lastReadMessageID` to its newest message at or before the cutoff,
whether that message was read or not, and sets `lastReadAt`. With nothing unread, it
changes nothing.

**Prune** deletes **read** messages older than the cutoff, measured by the server's
`time`. That time is assigned by the server, so unlike an RSS date it can't be in the
future on a publisher's whim. Unread messages are kept at any age. A subscription's
`retentionOverrideDays` replaces the cutoff with `now - days`, and negative values clamp
to 0. Prune, `deleteSubscription` and `deleteServer` return `RemovalResult`, with the
`attachmentLocalPath`s they orphaned. The store never touches files.

**Unread counts include muted subscriptions.** `UnreadCounts.bySubscription` has what a
badge policy needs either way. Priority inboxes (#41) leave muted topics out by default,
through `MessageQuery.includesMutedTopics` and `unreadCount(priority:includingMuted:)`.
Unread doesn't (`24-priority-inboxes.md`).

**Server auth.** `Server.authKindRawValue` is `none`, `basic` or `token`. The secret stays
in the Keychain, keyed by `Server.baseURL` (#3). `reportedBaseURL` holds `/v1/config`'s
`base_url`, so `ServerSnapshot.ntfyServer.hashBaseURL` works without a fetch.

## Two processes, one file

`SharedStoreTests` opens two containers on one temp file to stand in for the app and the
NSE. It checks that an insert from one is visible to the other's next fetch and count,
that both writing the same message leaves one row, and that everything survives a
reopen. Every store method saves before it returns, and autosave is off, so a write is
on disk at a known point.

That proves the data is shared, **not that the running app notices**. Nothing tells the
app's views that the NSE wrote. See #12 below.

## For later issues

- **#5**: build views from `AppEnvironment.store`, and show `startupFailure`. The root
  view's `.task` already calls `seedUITestFixtureIfRequested()`. UI tests pass
  `-PondpingUITesting -PondpingUITestFixture`. The shape is in `UITestFixture.topics`:
  5 topics (one renamed, one muted, one empty), 50 messages and 38 unread.
- **#6**: add servers with `addServer` (it dedupes by normalised URL) and store
  `config().baseURL` with `setReportedBaseURL`. Pass `advancesSyncMarker: true` from the
  stream and catch-up polls, and resume with `lastMessageID(for:)`.
- **#8**: the marker fields are `Subscription.lastReadMessageID` and `lastReadAt`, set by
  `markAllRead`. `setRead` on one message leaves them alone. (#8 made `lastReadAt` the
  marker message's server time and added `advanceLastRead`. See `07-last-read.md`.)
- **#10**: add a store method that sets `attachmentLocalPath` (relative to the App Group
  container). Delete the files listed in every `RemovalResult`. (Done: #10 added
  `setAttachmentLocalPath(_:id:attachmentURL:)`, which only writes while the row still has that
  URL. See `09-attachments.md`.)
- **#11**: call `prune(olderThan:)` with the app-wide cutoff. Per-topic overrides are
  already applied. Decide whether unread messages ever age out. (Done: #11 replaced it
  with `prune(_ rules:now:)`, made unread messages age out only when Keep Unread is off,
  and stores Never as -1. See `10-retention.md`.)
- **#12**: the NSE builds `SwiftDataStore(modelContainer: PondpingSchema.container(.appGroup))`.
  It upserts with **`advancesSyncMarker: false`**, and the extension target needs the same
  App Group. The app needs a way to notice NSE writes: refetch on
  `scenePhase == .active`, or listen to a Darwin notification the NSE posts.
