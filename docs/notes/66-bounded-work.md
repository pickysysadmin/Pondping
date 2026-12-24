# Large or crafted responses cost bounded work (#105)

Written 2026-12-22, from the fourth security audit. The byte limits (#48) held, but a body within
them could still hold millions of elements, and much of the work ran on the main actor. All the
findings held against the code except one, below.

## What changed

| Finding | Now |
|---|---|
| F-3feba2da4d: polls decoded on the main actor | Decoded off it, at most 20,000 lines, none over 1 MiB, with a cancellation check for each line |
| X-932ea824b7: no limit on elements | 20 tags, 8 actions, 100 headers or extras. A poll by id reads 256 KB and 64 lines, and stops at the match |
| X-d80fe16d08: bad account entries weren't counted | 500 entries read, good or bad, off the main actor |
| X-1a632b575f: same-second messages trimmed by id | Trimmed every 500 new messages, not once at the end |
| F-e56004b513: a store call for each delete and clear | Deletes or clears in a row go together. A cancel stops between calls |
| F-5a1c2afb76: reloads back to back | What a server sends reloads the panes at most every 250 ms. The reader's own changes still reload at once |
| F-0b4ae236dd: prune loaded whole rows | Pages of 1,000 light rows, each saved |
| F-79b0e788af: queued read clears had no limit | 10,000 a topic, the oldest messages' dropped first |
| X-ff67ee3148: deleting files froze the app | Off the main actor, and no folder is listed |
| X-9f4dd122ec: Settings and the launch sweep walked every file | Off the main actor |
| F-3aae09789d, F-88c62a0034: images on notifications | Refused over the app's own pixel limit (every image in the file since #126, `82-attachment-shares.md`) |

## Choices worth knowing

- **`async` alone doesn't leave the main actor.** With approachable concurrency a plain
  `nonisolated async` function runs on its caller's actor. Work on a whole body or folder needs
  `@concurrent`.
- **A poll cut at 20,000 lines is a cut poll** (#100), so it's carried on and loses nothing. That's
  80,000 messages a catch-up, eight times what a topic keeps.
- **Bad elements count.** Eight bad actions before a good one lose the good one. ntfy sends at most
  three.
- **An action with too many headers is dropped, not cut.** A request with some of its headers isn't
  the one the publisher asked for.
- **A message over 256 KB shows the generic text in its notification.** The app's next catch-up
  stores it.
- **Dropped clears aren't sent.** Those messages stay read here and unread elsewhere. It takes a
  server that refused 10,000 of them.
- **`AttachmentDownloader.removeFiles` returns before the files are gone.** A download waits for it
  before installing, because it may use the same path. Tests wait with `finishRemovals()`.
- **`rmdir` instead of listing.** It refuses a folder with anything in it, so it also can't take a file
  the extension installs in between.

## The finding that didn't hold: JPEG scans (X-cc0469e6a0)

It supposed that ImageIO decodes any number of scans in a progressive JPEG. Measured on macOS 27.3 with
the app's own options, on a 7900×7900 grey JPEG with its last scan repeated:

| Scans | Time |
|---|---|
| 106 | 0.07 s |
| 500 | 0.26 s |
| 1,001 | 0.51 s |
| 1,206 | 0.002 s |

ImageIO gives up somewhere past 1,000 scans. A colour JPEG did the same, and returned in 0.01 s with
20,000. So a small file costs about half a second at worst, off the main actor, and the app doesn't count
scans. What was worth fixing is that a decode still queued for a row that has gone is now skipped.

## Tried and left out

X-1a632b575f also suggested a separate predicate for deleting by id, because `anyID || ids.contains(…)`
might not use the unique index. On 12,000 same-second rows, four batches took 0.058 s with it and 0.060 s
without, so it isn't there.

## Not measured

- How the system decodes a notification's image. The limit was cheap to apply, so it doesn't matter.
- Any of this on an iPhone.

## Tests

`BoundedWorkTests`, named after the findings. All of them failed with the fixes undone. The threat
model gained **I6g** (decoding) and **I16e** (files), and I6b, I6e, I16b and G3 gained the limits above.
