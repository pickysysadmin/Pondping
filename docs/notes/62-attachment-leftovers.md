# Attachment files nothing owned (#101)

Written 2026-12-22, from the fourth security audit. All the findings held against the code.

The 5 GB total, retention, deleting a message and Settings' usage only look at `Attachments/`. A
file anywhere else, or one no row points to, was storage a publisher could fill unseen.

## The caller owns the temporary file

`AttachmentFetcher` made a file and returned its URL. The file was lost when:

- **the install failed**, which a publisher could force with a name (below). Only a `catch` saw it;
- **the deadline or a cancel won the race** with a finished download. `withDeadline` drops the late
  result, so nobody learned the URL. A `defer` after the fetch wouldn't have helped.

Now the caller picks the path (`AttachmentTemporaryFiles.newFile()`), passes it to `fetch(to:)`, and
deletes it in a `defer` written before the fetch. `withDeadline` waits for the cancelled fetch to
end, so nothing writes the file after that. After an install the file has moved, and the `defer`
does nothing.

The notification image's copy works the same way (`PushAttachmentLoader.attach`). It's deleted
unless the notification took it. It didn't when the system refused the type, or when the time ran
out: `Delivery.update` now says whether it made the edit.

## What a killed process leaves

A `defer` doesn't run in a killed process. `removeLeftovers` deletes `attachment-*` entries in the
temporary directory:

| Where | When | Which |
|---|---|---|
| App | At launch, in `removeOrphans` | Older than this launch's downloader |
| Extension | At the start of each push that names a message | Over five minutes old, since another push may be under way |

They have separate temporary directories, so neither can clean up for the other. `expire()` still
doesn't wait for the cancelled download, because the notification matters more. The next push
cleans up.

## Names (F-e98e4e1928)

`safeFileName` removed leading dots, then spaces, so `! ..` became `..` and every install of it
failed. Dots and spaces now go together. It works on scalars, because a dot with a combining mark
is one `Character` that isn't ".".

A name could still fail to install. **Corrected by #126** (`82-attachment-shares.md`): macOS 27.3
refuses 32 or more combining marks in a row (this said over a hundred), and more than 255 UTF-16
units **decomposed**, which 120 characters can pass (86 Hangul syllables do). Both are limited now.

## Files an update replaced (X-5d5af58837)

`Message.apply` cleared the path without reporting it, so the old file stayed until the next
launch, even after the topic was deleted. `upsert` now returns an `UpsertResult` with
`supersededAttachmentPaths`. Sync passes them to `didRemove`, and `PushHandler` to `removeFiles`,
which has no default so that a caller can't forget it.

## Retention in the extension (X-87651d28a7)

A replayed or very late push downloaded a file that attachment retention had removed. The app
mirrors Delete Attachments After and Keep Unread Messages through `ExtensionPreferences`, and the
extension's `decide` takes `isAgedOut`. Until the updated app has launched once, there's no mirrored
value and the extension keeps files as before.

## Tests

`AttachmentLeftoversTests`, named after the findings, and one in `ExtensionPreferencesTests`. With
the fixes undone, each finding's tests failed.

The extension's own target can't be unit tested, so its calls in `rewrite` were checked on an iPad
with real pushes and the app stopped (2026-12-22):

- An image went on the notification. The system moves the file out of the copy's folder and leaves
  the folder, empty. A push over five minutes later removed it.
- An SVG the system refuses left no copy, and `! ..` was kept as `attachment`.
- An update's old file was gone after its push.
- A file planted in the extension's temporary directory went with the next push if it was old. A new
  one and one without the `attachment-` prefix stayed.

Killing the extension partway through a real download wasn't managed: 5 MB arrives too quickly.

The threat model gained **I16c** (no leftovers) and **I16d** (retention in the extension).
