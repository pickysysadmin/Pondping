# Attachments that arrive while the app is closed (#33)

Written 2026-12-04.

## The symptom

A message with a 9 kB `.txt` attachment arrived by push at 02:41. Opened at 08:40, the
detail said "Expired. The server no longer has this file, and it wasn't downloaded." The
server's default attachment expiry is three hours, and nothing downloaded the file in that
time. This is the bug #10 was meant to fix (`09-attachments.md`).

## Why nothing downloaded it

1. **The extension only fetched images.** `PushAttachmentLoader.load` returned early unless
   the type started with `image/`. Everything else was "left for the app's next sweep".
2. **The app sweeps only when it runs.** `downloadPending()` ran at launch, on returning to
   the front, after a sync that wrote something, and on the extension's Darwin signal. That
   signal isn't delivered to a suspended app.
3. **Background refresh didn't sweep either.** It ran `sync.refresh()`, and sync queues a
   sweep only when it writes. The extension had already stored the message, so there was
   nothing new to write. And the sweep was started without awaiting it, so even when one was
   queued, iOS suspended the app as soon as the task's handler returned.

The BGTask was scheduled correctly. It just never did anything for attachments, and iOS
doesn't promise to run it within three hours overnight anyway.

**Eric's server is now at 72 hours** (`attachment_expiry_duration: 259200` from
`/v1/account`, checked 2026-12-04). The message said Expired at 08:40, so its `expires` was
stamped under the old three-hour setting: ntfy writes `expires` when the file is uploaded,
and changing the setting doesn't move it for files already there. At 72 hours the bug would
rarely show on his server, but it's still there, and a stock server keeps files for three
hours.

## What changed

- **The extension keeps every type (`PushAttachmentLoader`).** It still uses the same
  `AttachmentPolicy` and the reader's policy (Always, Wi-Fi Only, Never) from the App Group
  mirror. It still fetches only from the subscription's own server, never an external host,
  and still caps a file at 5 MB whatever the reader's cap is. Only images go on the
  notification (`showsInNotification`). Other files are only kept, and the extension
  reports the outcome `rewritten.file`. The decision is a static `decide`, so it can be
  tested without a store.
  Since #126 a repeated push downloads nothing (`82-attachment-shares.md`); the sweep still does.
- **Background refresh awaits a sweep, as its last step (`AppEnvironment`).** This picks up
  what the extension left: files over 5 MB, files waiting for Wi-Fi, a download the
  extension's 30 seconds cut off, and topics with no push at all. It's last so that it can't
  delay the push token refresh.
- **`downloadPending()` passes cancellation through.** When iOS ends a background task, the
  task is cancelled, and now so is the sweep. The download under way stops with a
  `CancellationError` and stays queued. Before, the app was suspended mid-download, the
  request failed as a network error, and the file counted as failed (not retried by itself)
  until the next launch.

Nothing new leaves the device: the same requests go to the same server, under the same
policy. There's no new entitlement or background mode.

## The trade-off

**Extension first, BGAppRefresh as a safety net, and no background `URLSession` for now.**

- The extension is the one piece of code that's sure to run while the server still has the
  file. Its memory doesn't depend on the file's type: the fetcher streams to disk in 256 KB
  chunks, and nothing is decoded (`17-extension-memory.md`).
- **The cost is time.** The notification is shown only once the extension finishes, so a
  file delays the banner by however long it takes to download. A 9 kB text file takes
  milliseconds. The worst case is a 5 MB file on a poor connection, bounded by the existing
  15 s per-request and 20 s overall timeouts, after which the text is shown anyway. Images
  already paid this cost. For other files it buys the file rather than a preview, which is
  what the reader wants by morning.
- **Wi-Fi Only on cellular costs nothing.** The system refuses the request at once
  (`networkUnavailableReason`), the extension moves on, and the file waits for the app's
  sweep or the next background refresh, as before.
- **A background `URLSession` would cover what's left**: files over 5 MB, and Wi-Fi Only
  files that should download as soon as Wi-Fi returns without the app running. It needs no
  new entitlement, but it's a different design. A download task can't stream under a cap,
  so it would have to cancel from the progress callback. The finished file arrives through
  `handleEventsForBackgroundURLSession` in whichever process the system wakes, which then
  has to install the file and record it. Credentials would go into a request the system
  holds onto. That isn't worth it until a file over 5 MB actually expires on someone.

## Checking it on a device

The simulator doesn't run the extension for a real push, so this is checked on an iPhone.
To see the bug at all, the server's attachment expiry has to be shorter than the time the
app stays closed. Eric's is 72 hours, so a check uses a file the server expires sooner (for
example, a test server, or `attachment-expiry-duration: 10m` for the check). Alternatively,
check that the file is kept before opening the app: see step 3.

1. Settings → Storage: Download Attachments **Always**, Size Limit 15 MB.
2. Force-quit Pondping, so the extension is the only thing that can run. Publish a text file
   to a relay topic on the reader's own server:
   `curl -T notes.txt -H "Filename: notes.txt" https://<server>/<topic>`.
3. Without opening the app, copy the App Group container over USB and look under
   `Attachments/<subscription id>/<message id>/notes.txt`. Alternatively, wait past the
   server's expiry, then open the message: it should show Open and Share, and "Kept on this
   device. The server's copy has expired."
4. Repeat with a PDF and with an image: the image should still show on the notification, and
   the PDF shouldn't.
5. Publish a 7 MB file with the app closed. The extension leaves it, because it's over 5 MB.
   It should download on opening the app, or in a background refresh, if iOS runs one.
6. Wi-Fi Only, on cellular: the text file shouldn't download. On Wi-Fi, opening the app
   should download it.
7. Settings → About → **Last Push Memory** after the text-file push: it should stay around
   4–6 MB.

## Tests

- `PushAttachmentLoaderTests`: the #33 case (a pushed `.txt` file is kept and no longer
  queued six hours later), every type kept with only images shown, credentials and the
  Wi-Fi flag, the cap as the smaller of the reader's and 5 MB for every limit, skips
  (over the cap but left queued for the app, external, expired, Never), no second fetch,
  and a failure left queued.
- `AttachmentDownloaderTests.cancellation`: cancelling the caller of `downloadPending()`
  stops after the file under way, and the next sweep fetches both files.
