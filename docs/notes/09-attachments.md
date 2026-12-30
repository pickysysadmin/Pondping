# Attachments that don't expire (#10)

These decisions were made on 2026-11-27 while adding attachment downloads.

The problem being fixed is the official app showing "Expired" by morning (ntfy-ios PR 56).
The server's `attachment.expires` only says when the server stops serving the file, which
is three hours by default. Pondping downloads the file when the message arrives and keeps
it until the message itself is deleted, or pruned (#11).

## What's there

| File | Contents |
|------|----------|
| `Attachments/AttachmentPolicy.swift` | `AttachmentDownloadPolicy`, `AttachmentSizeLimit`, `AttachmentPreferences`, `AttachmentOrigin` (own server or external), and `AttachmentPolicy.decide`, the pure decision |
| `Attachments/AttachmentFiles.swift` | The on-disk layout, path safety, install (backup exclusion and file protection), remove, the orphan sweep and the size total |
| `Attachments/AttachmentFetcher.swift` | `AttachmentFetching`, the `URLSession` fetcher that streams to a temporary file under a cap, its redirect rule, and `OfflineAttachmentFetcher` |
| `Attachments/AttachmentTemporaryFiles.swift` | Downloads under way and the notification image's copy, and the sweep for what a killed process left (#101) |
| `Attachments/AttachmentDownloader.swift` | The app's `@Observable` queue: sweeps, taps, failures, removal, orphans. `AttachmentState` is what the detail shows |
| `Features/Messages/AttachmentView.swift` | `AttachmentSection` (the detail's slot), `AttachmentImage` and `AttachmentImageCache` (ImageIO downsampling) |

The store gained `setAttachmentLocalPath(_:id:attachmentURL:)`,
`messagesAwaitingAttachment(now:)` and `attachmentLocalPaths()`. `SidebarModel` gained
`server(forSubscription:)`. `SyncEngine` and `SubscriptionManager` take a `didRemove`
closure for the `RemovalResult`s they used to throw away.

## Decisions

**External links wait for a tap (decided with Eric).** A publisher can attach a link to
any host (`X-Attach: https://…`). Downloading it automatically would send a request from
the reader's device to a host the publisher chose, for every message, which reveals the
reader's IP address and when they're online. So only files on the subscription's own
server download by themselves. An external attachment shows "Hosted on <host>. Downloading
it sends a request to that host." with a Download button. Once tapped, it's kept like any
other attachment, and the status keeps naming the host (#57, below).

**"Own server" means scheme, host and port** match the address the server was added under
or its reported `base-url`, with default ports filled in. The match is exact, not a
suffix match. Hosts are compared ignoring case and a trailing dot (Pondscroll's
`FaviconLoader.matches`). ntfy builds file URLs from its `base-url`, so a server added by
IP address whose `base-url` is a domain name sees its own files as external. `/v1/config`
doesn't report `base-url` (see `05-sync.md`), and since #49 a reported one only counts when
it's the same origin as the added address anyway (`29-reported-base-url.md`), so that case
stays.

**Credentials go to the reader's own server only.** For those requests, a redirect off
that scheme, host and port is refused, so `Authorization` can't follow it. A request for
an external link carries no credentials and follows redirects. Both use an ephemeral
session, the same rule as action buttons (#7).

> **Changed in #50.** An automatic download refuses a redirect off the file's origin too,
> with or without credentials, so a server can't bounce a no-tap download to another host.
> Only a tap without credentials follows one anywhere. See `30-redirects.md`.

**Policy: Always, Wi-Fi Only or Never, plus a size cap of 5, 15 or 50 MB, or no limit.**
The defaults are **Always and 15 MB**. 15 MB is ntfy's default `attachment-file-size-limit`,
so out of the box everything a stock server accepts downloads. A default of Wi-Fi Only
would miss files that expire overnight, which is the bug. A tap on Download overrides the
policy, the cap and the external rule. Nothing overrides expiry: a server that has
dropped the file answers 404.

> **Changed in #48.** No download is unlimited any more: a tap stops a little past the
> declared size, and every download, No Limit included, stops at 1 GB. See
> `27-response-size-limits.md`.

> **Changed in #71.** Automatic downloads also stop at 5 GB of attachments in total, or
> when the device is down to 1 GB free; a tap still downloads. See `39-storage-caps.md`.

**Wi-Fi Only is `allowsExpensiveNetworkAccess = false` plus
`allowsConstrainedNetworkAccess = false`** on the request, not a path monitor. The system
decides what's expensive (cellular, a personal hotspot) or constrained (Low Data Mode) at
the moment of the request. A refused request comes back with `networkUnavailableReason`,
which the downloader reads as "waiting for Wi-Fi". That isn't a failure, so the next sweep
tries again. On a Mac this means anything but a tethered phone. The footer says
"Wi-Fi Only waits out cellular and Low Data Mode".

**The cap is enforced while the bytes arrive.** A declared `Content-Length` over the cap
is refused before reading, but an external link may have no size, and a server can lie.
The fetcher streams `URLSession.bytes` to a temporary file in 256 KB chunks and stops at
the cap. It doesn't use `URLSession.download`, which writes to disk but can't stop
partway. It doesn't buffer a `Data` either, because the NSE's memory limit (#12) is tens
of megabytes.

**Layout: `Attachments/<subscription id>/<ntfy id>/<name>`** in the App Group container.
The issue said `attachments/<subscription>/<message id>`. The file keeps the publisher's
name, because the share sheet and Quick Look show it: `sPs71M8A2T.png` means nothing to
whoever receives a shared `backup.log`. The folder per message keeps two messages with
the same file name apart. A name with no extension gets the MIME type's, because Quick
Look goes by it. The store keeps the path relative to the container. Both the id and the
name come from outside, so they're reduced to safe characters: the id to letters, digits,
`-` and `_` (real ids pass through unchanged), and the name to letters in any script,
digits, spaces, `-`, `_` and `.`, with no leading dot. `AttachmentFiles.url(for:)` refuses
any stored path that isn't under `Attachments/` or that has an empty, `.` or `..` part.

**Every file is excluded from backup and gets `completeUntilFirstUserAuthentication`** on
iOS, so the NSE can write while the device is locked. The Mac has no per-file protection
classes. The simulator doesn't keep them either: the attribute reads back nil, so
`AttachmentFilesTests` checks it only on a device.

**One queue.** `messagesAwaitingAttachment` returns every message with an attachment
that's neither downloaded nor expired, newest first. `downloadPending()` works through it
one file at a time. It runs after every sync write (the environment's sync closure
queues it without awaiting it), at launch, and when the policy or the limit changes. A
call during a sweep asks that sweep to go round once more, as `SyncEngine.refresh` does.
External links and over-limit files come back on every sweep and are skipped by the
policy. That's a cheap check, and it keeps the queue a plain query.

**Failures.** A failed automatic download isn't retried during the same launch, as
Pondscroll's `FaviconLoader` does: a file the server answers 500 for would otherwise be
fetched after every message. The detail offers Try Again. Changing the policy or the
limit clears the failures, since a file over the old limit may fit under the new one.

**Races.** `setAttachmentLocalPath` only writes while the row still has the URL that was
downloaded. An update (#6) that replaces the attachment while the download runs, or a
delete, makes it return false, and the downloader deletes the file it just installed.

**Removal.** The store still never touches files. Each `RemovalResult` goes to
`AttachmentDownloader.removeFiles`: sync's `message_delete`, unsubscribing, and removing a
server. **#11 must do the same with `prune`.** At launch, `removeOrphans()` deletes any
file under `Attachments/` that no row points to. That covers what the per-delete cleanup
can't see: a download whose store write failed, and a crash between install and record. (An
update that changed the URL was on this list until #101; `upsert` now reports the old file.) It's skipped if a download ran while it was
reading the paths.

**A stored path whose file is missing is fetched again** (#82, which replaced the
original rule here). The launch-time orphan sweep clears the path of every row whose file
is gone, so the queue ("path is nil") takes it while the server still has it. The sweep
also leaves any file installed in the five minutes before it started, because the
extension installs and records without telling the app. See `48-attachment-queue.md`.

**What the detail shows** (`AttachmentState.resolve`, in this order):

| State | Shown |
|---|---|
| A local file | An inline image (downsampled to 2048 px, tap for Quick Look), or for other files Open (Quick Look, or drawn when it's markdown, #147) and Share. The status is "Kept on this device.", plus "The server's copy has expired." when it has |
| Downloading | A spinner |
| No local file, server copy expired | "Expired. The server no longer has this file, and it wasn't downloaded." No button. **The only state that says Expired** |
| Failed | The reason, and Try Again |
| Waiting for Wi-Fi | That, and Download, which goes over cellular |
| Not downloaded | The reason (external host, Never, over the limit) and Download |

**An external file keeps naming its host (#57).** Once it's local, waiting for Wi-Fi or
failed, the line adds "Downloaded from <host>." (local) or "Hosted on <host>." (the other
two), after the expired-copy sentence where that applies. Own-server files read as above.
"External" is `AttachmentOrigin.of` against the subscription's server, as the downloader
decides it, so nothing is stored. The host is the link's, not where a redirect ended:
since #50 a tapped download without credentials follows redirects anywhere, and the line
describes the link the reader chose.

**List rows show a 56-point thumbnail** for a downloaded image, from the local copy only.
A row never fetches anything. Decoded thumbnails are kept in an `NSCache`. The row's
VoiceOver label adds "attachment, <name>".

**Settings, Storage:** Download Attachments, Size Limit (disabled under Never), and the
total size of `Attachments/`, measured when Settings opens. There's no "delete
downloaded attachments" button. Deleting a file would bring back exactly the "Expired"
this issue removes, and retention (#11) is the right control.

**Test runs never download.** Offline UI-test runs and the unit-test host get
`OfflineAttachmentFetcher`, which fails every fetch, and a scratch folder
(`tmp/PondpingTestAttachments`) that's emptied at launch. The live-store test keeps its
files next to its store, so its reset removes both. The fixture writes a generated PNG
for `fx0m3`, whose server copy expired a minute after it was sent: that's the acceptance
case in the UI. `fx0m15` has expired with no copy, and `fx1m3` is an external link on
`files.elsewhere.example`.

**Quick Look loads nothing remote (#53).** An HTML or SVG attachment can point at a
publisher's server, but Pondping's preview, on iOS and on the Mac, blocks remote loads and
scripts (OS 27.3). This is the OS's behaviour, not Pondping's, so re-check it after major
releases. See `32-quick-look-remote-loads.md`.

**#33 closed a gap:** the extension fetched only images, and background refresh never
swept, so a pushed text file still expired overnight. See `20-background-attachments.md`.

## Tests

- `AttachmentPolicyTests`: every policy, size limits at and over the cap, unknown sizes,
  expiry, local copies, taps, origin matching (case, ports, trailing dot, subdomains,
  scheme, `base-url`), the display-state order, the buttons, and the settings' defaults
  and persistence.
- `AttachmentFilesTests`: layout, extensions, hostile ids, refused paths, install
  (replace, backup exclusion, protection on a device), remove and the orphan sweep.
- `AttachmentFetcherTests`: the body, credentials, the network flags, the cap by header
  and by bytes, and status mapping.
- `AttachmentStatusTextTests`: an external file's host once downloaded (with and without
  the expired-copy sentence), waiting for Wi-Fi and failed; own-server files unchanged.
- `AttachmentDownloaderTests`: **the acceptance case** (downloaded with a 60-second
  expiry, delivered again an hour later, still `.local` and no longer queued), Expired
  without a copy, credentials only to the server, external links on a tap, policy skips,
  a policy change, failures and Try Again, waiting for Wi-Fi, the update race, and
  removal plus orphans.
- `SyncEngineTests` and `SubscriptionManagerTests`: deletes pass their files on.
- `AttachmentTests` (UI): the downloaded image after expiry, Expired, and an external
  link through Download to Try Again, still naming its host.

## For later issues

- **#11:** pass `prune`'s `RemovalResult` to `environment.attachments.removeFiles`. The
  Storage footer still says messages are kept until you delete them. Retention goes in
  the same section, under the attachment rows. (Done, with its own Retention and Usage
  sections, and a pruned file isn't downloaded again. See `10-retention.md`.)
- **#12:** the NSE uses `AttachmentPolicy`, `AttachmentFetcher` and `AttachmentFiles`
  directly. `AttachmentDownloader` is main-actor app code. Three things to know:
  - **The policy lives in `.standard` `UserDefaults`, which the extension can't read.**
    Move `attachments.policy` and `attachments.sizeLimit` to an App Group suite (keep
    reading the old keys once), or have the app mirror them there.
  - The extension has about 30 seconds and a tight memory limit. `AttachmentFetcher`
    streams to disk, but cap the size lower in the extension, and leave anything bigger
    to the app's next sweep. A path the extension records is the app's to show.
  - Record the path with `setAttachmentLocalPath(_:id:attachmentURL:)`, which ignores a
    row whose attachment has changed. A notification can show the image as a
    `UNNotificationAttachment`, but iOS moves the file it's given, so give it a copy.
- **#16:** check `quickLookPreview` and `ShareLink` in the Mac detail.
- **#17:** the list's thumbnail check runs `fileExists` per row on every draw. Measure it
  with the 500-row list.
