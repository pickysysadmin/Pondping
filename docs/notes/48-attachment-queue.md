# The download queue, the orphan sweep and the attachment session (#82)

Written 2026-12-20, from the third security audit's findings F-b2f2aafcc4, X-1eaebd1f08
and F-09f65ca46c. All three were checked against the code before fixing, and all three
held.

## The queue is read in pages (F-b2f2aafcc4)

`messagesAwaitingAttachment` was one fetch with no limit. It built a full
`MessageSnapshot` (a body of up to 32 KB, with the actions decoded) for every row in
every topic that had an attachment and no local path. An external link never downloads
by itself (I14), so such a row stays in that set until it's deleted. A publisher could
fill a topic with them, up to the 10,000-row cap (#52), and every sweep after every sync
loaded all of them.

Now:

- **`messagesAwaitingAttachment(now:offset:limit:)`** returns a `PendingAttachmentPage`
  of `PendingAttachment` values: the id, time, read state and attachment fields, with
  `propertiesToFetch` set to those columns. There's no body and no actions.
  `fetched` counts every row read, expired ones included, so the caller pages by rows
  read rather than rows returned. The sort is `(time desc, ntfyID)` (since #117 the row's
  own id, because two topics can share both), so rows that share
  a time can't straddle a page twice or not at all.
- **The sweep reads 500 rows at a time** (`AttachmentDownloader.sweepPageSize`). A
  recorded file leaves the queue and moves the later rows up, so the next offset is
  `offset + fetched − recorded`. Anything else that changes the queue mid-pass (a
  delete, the extension's own download) can make a page skip a row. The next pass
  takes it, and every sync and every extension signal starts one.
- **Slow servers still go last (#81, I6b).** The pass reads the queue once leaving slow
  servers' rows out, then, only if any server is slow, a second time taking only theirs.
  That keeps #81's order without holding the slow servers' rows in memory between the
  two reads.
  (Since #114 each server has a sweep of its own, which reads only its topics' rows, `72-server-lanes.md`.)

**Why rows the policy never downloads aren't left out of the fetch.** The issue asked for
that, and it isn't possible in a `#Predicate`. I14's rule is `AttachmentOrigin.of`:
scheme, host and port compared case-insensitively, with default ports and a rooted
name's trailing dot, plus a check of the path for the file route. A prefix match on
`<address>/file/` would have dropped files that `AttachmentOrigin` accepts (the
`F-e7743a9e61` spellings), and a publisher can put `/file/` in an external URL anyway,
so it wouldn't have bounded anything. A stored "never automatic" flag would need a
schema version, and it goes stale when a server's accepted `base_url` changes. Each
external row now costs a few hundred bytes inside one page, and one origin check per
pass.

`PendingAttachment` replaces `MessageSnapshot` as the input to `attempt`. A tap still
starts from the full message, through `PendingAttachment.init?(_:)`.

## The orphan sweep and the extension (X-1eaebd1f08)

`removeOrphans` read the stored paths, checked that the **app** hadn't installed
anything meanwhile, then walked `Attachments/` and deleted every file not in what it
read. The extension installs a file and then records it, in its own process. A file it
installed after the read, or before the read but recorded after it, was deleted, and the
row kept its path. The queue is "path is nil", so the row was never fetched again, and
once the server's copy expired it said Expired: the outcome #10 exists to prevent.
`11-push.md` called the window "a few milliseconds" and said the next sweep would
download the file again. Neither was true: the window ran until the walk ended, and no
sweep took the row.

Two fixes, each enough for this race on its own:

- **Recent files are left alone.** `AttachmentFiles.install` sets the file's
  modification date to when it was installed. A move keeps the old date, which is when
  the download began. `removeFiles(notIn:installedBefore:)` skips any file dated after
  the cutoff, or whose date can't be read. `removeOrphans` passes five minutes
  (`orphanGrace`) before it started, which is longer than the extension's whole run
  (about 30 s) between installing and recording. The cutoff is taken from the device's
  clock, not the downloader's injectable `now`, because file dates are on that clock. An
  orphan younger than the grace waits for the next launch, as the `installCount` skip
  already did.
- **A lost file is fetched again.** After the walk, `removeOrphans` clears the stored
  path of every row whose file is missing (`clearAttachmentLocalPaths`), so the sweep
  that follows queues the row. This replaces #10's "a stored path whose file is missing
  counts as not downloaded, and isn't queued automatically" (`09-attachments.md`). It
  also covers a restore from backup: attachment files are excluded from backup, so a
  restored store pointed at files that weren't there. Clearing the path doesn't bypass
  anything: the policy still decides, so a file past attachment retention is skipped as
  aged out, and an expired one says Expired.

Clearing a path can't race the extension: the extension installs before it records, so a
recorded path whose file is missing isn't one it's halfway through.

## The attachment session keeps no cookies (F-09f65ca46c)

`AttachmentFetcher.sharedSession` was `.ephemeral` with only its timeouts set. An
ephemeral session keeps its own in-memory cookie store and URL cache for as long as it
lives, and this one is static, so it lives for the whole app run. That's the trap #73
found in the action session (`41-request-state.md`). A host's `Set-Cookie` came back on
every later download from it, from any message, topic or server. A cookie that a
sibling subdomain set for the parent domain also rode along on credentialed downloads
from the reader's server. It now sets `httpCookieStorage = nil`,
`httpShouldSetCookies = false` and `urlCache = nil`, the same as `actionSession`. Its
doc comment had already claimed "no cookies".

The extension passes its own session (`PushAttachmentLoader`), which lives for one push.

## Threat model

Eric approved two additions (2026-12-20):

- **G3** now says the attachment download queue is read in pages of id, time and
  attachment fields only, enforced by `messagesAwaitingAttachment` and the sweep.
  `f_b2f2aafcc4_queuePages` is tagged `G3`.
- **I15** now says the app's attachment session keeps no cookie store or cache, enforced
  by `AttachmentFetcher.sharedSession`. `f_09f65ca46c_attachmentSessionKeepsNoCookies`
  is tagged `I15`.

Each tagged test was checked by breaking its rule: with no `fetchLimit`, a page held 250
rows; with the cookie lines removed, the session had an ephemeral cookie store. Both
tests failed.

## Tests

- `AttachmentDownloaderTests.f_b2f2aafcc4_queuePages`: pages hold at most `limit` rows,
  with no overlap or gap where rows share a time, newest first.
- `AttachmentDownloaderTests.f_b2f2aafcc4_sweepPagesPastExternalLinks`: 1,200 external
  links with one of the server's files every hundred rows. Every server file downloads
  once, across three pages, and the links stay queued. It fails if the offset doesn't
  step back by the recorded files.
- `AttachmentDownloaderTests.x_1eaebd1f08_orphanSweepAndExtension`: an unrecorded,
  just-installed file survives the sweep, and a row whose file is gone is queued and
  fetched again.
- `AttachmentFilesTests.x_1eaebd1f08_installDateAndCutoff`: install dates the file by
  when it landed, and the walk deletes only files older than the cutoff.
- `AttachmentFetcherTests.f_09f65ca46c_attachmentSessionKeepsNoCookies`.
- `AttachmentDownloaderTests.removal` backdates its stray file past the grace.
- `f_ba47405925_slowServerDoesNotStallSweep` (I6b) is unchanged and still green.
