# The Notification Service Extension's memory (#24)

Written 2026-12-01. Follows #17's measurement in `16-accessibility-and-performance.md`.

## Summary

**The extension uses 4–6 MB, and the inbox wasn't built.** #17 measured 29–49 MB with
Xcode attached, against the roughly 24 MB usually quoted for an extension. Measured without
a debugger, a Release build peaks at 4.0–4.3 MB in a fresh process and 6.2 MB in one that
has already handled several pushes. Memory doesn't grow with the size of the store. #17's
numbers were the debugger's overhead.

**Decision (Eric, 2026-12-01): skip the inbox for now.** The extension keeps opening the
SwiftData store. The inbox design is kept below in case the numbers change.

## Measuring without a debugger

`MemoryProbe` (`Push/ExtensionMemory.swift`) reads `phys_footprint` (the number jetsam
counts) after each step of a push. At the end it saves an `ExtensionMemoryReport` (step
sizes, the process's peak `ledger_phys_footprint_peak`, and the outcome, never anything
about the message) to the App Group suite under
`ca.pickysysadmin.Pondping.diagnostics.extensionMemory`. The report is saved before the
content handler is called, because the system can end the process as soon as it has the
content.

- **In the app:** Settings → About → **Last Push Memory** shows the last peak. The row only
  appears once a push has come in.
- **Over USB, with every step:**

  ```sh
  xcrun devicectl device copy from --device <udid> \
    --domain-type appGroupDataContainer --domain-identifier group.ca.pickysysadmin.Pondping \
    --source Library/Preferences/group.ca.pickysysadmin.Pondping.plist --destination prefs.plist
  ```

  The report is a JSON string under that key. `plutil -extract` can't read it, because
  the key contains dots, so use Python's `plistlib` instead.
- **A fresh process:** find the extension's pid with
  `xcrun devicectl device info processes`, end it with
  `xcrun devicectl device process signal --pid <pid> --signal SIGKILL`, then publish.
  Otherwise the next push lands in a warm process, and the peak covers every push that
  process has handled.
- **The `os.Logger` line from #17** is still logged, but it never showed up in a device's
  log archive, and that wasn't investigated further. The App Group report replaces it.

### A Release build on a device needed an APNs fix

A Release build run from Xcode is development-signed, so its APNs tokens are sandbox
tokens. But `RelayRegistration.Environment.current` was `production` in every non-Debug
build, so the relay sent to the wrong APNs host, APNs answered `BadDeviceToken`, and the
relay deleted the token. Nothing arrived. The environment now comes from the
`aps-environment` in the embedded provisioning profile (`embedded.mobileprovision`; on
the Mac, `Contents/embedded.provisionprofile` and `com.apple.developer.aps-environment`).
App Store and TestFlight builds carry no profile, so they fall back to `production`, as
before. Debug builds without one fall back to `sandbox`.

## The numbers

On Eric's iPhone (iPhone 18 Pro), a Release build installed with `devicectl`, with no
debugger, on topics on his own server. Each row is one report (sizes in MB):

| Push | launch | store | lookup | fetch | upsert | badge | content | attachment | **peak** |
|---|---|---|---|---|---|---|---|---|---|
| Plain text, first push | 2.2 | 2.9 | 3.4 | 3.7 | 3.8 | 3.9 | 4.0 | | **4.0** |
| Markdown, ~3.9 KB, fresh process | 2.3 | 2.9 | 3.4 | 3.7 | 3.8 | 3.9 | 4.1 | | **4.3** |
| 4.5 MB 6016×6016 JPEG, fresh process | 2.2 | 2.9 | 3.4 | 3.7 | 3.8 | 3.8 | 3.9 | 4.2 | **4.3** |
| Same JPEG, warm process | 4.1 | | | | | | 4.1 | 4.1 | **6.2** |
| Burst of 8 at once, warm process | 4.4 | | | | 4.5 | | 4.6 | | 6.2 (the JPEG's) |

- Opening the store costs about 0.7 MB. SwiftData opens it lazily.
- The image isn't decoded in the extension. It's downloaded to a file, copied, and handed
  to `UNNotificationAttachment`, and the system makes the thumbnail in another process.
  Files over 5 MB (`PushAttachmentLoader.sizeLimit`) are left for the app. Since #33,
  files of every type are downloaded, streamed to disk the same way, so the type doesn't
  change the memory.
- An ntfy body over 4 KB becomes an attachment on the server, so a long markdown message
  arrives as a file, not as a bigger body.

### Store size doesn't matter

The worry was that a reader with a long retention, or a large unread backlog, would push
the extension over the limit. A throwaway test ran the real `PushHandler` against on-disk
stores on the Mac, each size in a fresh test process, half the messages unread, with
~340-character bodies. It handled a new message, then an update (a new id carrying an old
`sequence_id`, which scans the unindexed `sequenceID` column). Memory added on top of the
test host:

| Messages | Store file | Unread | Added |
|---|---|---|---|
| 0 | — | 0 | 0.1 MB |
| 5,000 | 4 MB | 2,500 | 0.4 MB |
| 50,000 | 46 MB | 25,000 | 0.3 MB |
| 200,000 | 184 MB | 100,000 | 0.4 MB |

Here's why it stays flat. The extension looks a message up by `(subscriptionID, ntfyID)`,
which is unique and indexed. The badge uses `fetchCount`, which is a SQLite `COUNT` that
loads no rows, on `subscriptionID` and `isRead`, which are both indexed. A scan goes
through SQLite's fixed-size page cache, and clean file pages don't count toward the
footprint. What would break this is a new step in the extension that *fetches* rows in
proportion to the backlog, for example `messages(matching:)` without a limit, or an
unread fetch instead of a count. Keep the extension to lookups by key and counts.

## Revisit if

- **Last Push Memory** goes above about 12 MB, or reports with `expired` / a generic
  outcome show up where a rewrite was expected.
- The extension gains work: decoding images (for example, to resize), decryption (#19, if it's
  ever reopened),
  or anything that fetches lists from the store.
- Apple documents a lower limit.

## The inbox, if it's ever needed

This is Eric's design from #24, recorded so it doesn't have to be worked out again.

- **The extension doesn't open SwiftData.** It writes the fetched message (the ntfy JSON
  as received) to its own file in an inbox folder in the App Group container, one file
  per message, so two pushes at once can't interleave. It builds the notification from
  what it already holds.
- **The app moves the inbox into the store** at launch, on returning to the foreground,
  on background refresh, and on the store-change Darwin signal. Then it deletes what it
  moved. `upsert(…, advancesSyncMarker: false)` already dedupes by ntfy id, so a message
  that also came by sync or stream is stored once. Messages must be upserted before
  their files are deleted.
- **The extension's lookups move to a small file** the app writes whenever subscriptions
  change: topic hash → server, topic, subscription id, display name, muted,
  critical-alerts opt-in. Credentials stay in the Keychain.
- **The badge** becomes the app's last unread count, written with that file, plus the
  number of files in the inbox. A message that's already stored counts twice until the
  move, so the move has to correct the badge.
- **To check:** Mark as Read and view actions on a message that's still in the inbox
  (#13), deep links to one (#8), the push health check (#13), critical alerts (#15),
  attachments the extension downloads (#10, which today calls `setAttachmentLocalPath` on
  the stored row), and two notifications arriving at once.
- **What it would save:** about 1.5 MB of the 4 MB, going by the step sizes (store open
  plus lookup plus upsert). It would also be the only route for a message into the store
  that isn't the store itself.

The other options from #24, if the inbox turns out to be too much: a lighter SwiftData
configuration (for example, a `ModelConfiguration` with only the models the extension
needs), or skipping image work in the extension.
