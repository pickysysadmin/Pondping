# Total storage caps (#71)

Written 2026-12-18, from the second security audit's findings F-2ac0667fd0 and
F-e13b5fe0b1 (one defect reported twice), X-ce32bced31 and X-6b9b13fe65.

#52 capped how many messages a topic keeps (10,000), but nothing capped the bytes.
Automatic attachment downloads had only a per-file cap (15 MB by default), with no total
and no free-space check, in the app's sweep and in the extension alike. `keepsUnread`
keeps an unread flood, so a publisher could make one topic hold about 150 GB of files.
Message bodies of up to 1 MiB (the stream's line cap) were stored 10,000 per topic, so a
server with a raised `message-size-limit` could make one topic about 10 GB of the store.

## The deciding facts

- **Can one publisher keep uploading over days?** Yes. ntfy's per-visitor limits are a
  total of attachments the server holds at once and a daily bandwidth, both per visitor
  (IP or user), and files expire from the server after three hours by default. A
  publisher who stays under them uploads again the next day, from as many addresses as
  it has. The server's limits slow a flood down; they don't stop it adding up on the
  device, which keeps every file after the server drops it (#10).
- **Do servers allow bodies far above 4 KB?** Only if the admin raises
  `message-size-limit`, which ntfy's docs advise against. A stock server turns a longer
  body into an attachment. A compromised server (P5) can send anything up to the line
  cap.

So the attachment findings hold on a stock server, and the body finding only with a
raised limit or a compromised server. Both are fixed.

## Attachments: a total and a floor

**`AttachmentStorage`** (`Attachments/AttachmentPolicy.swift`) is the room automatic
downloads have left: the allocated size of `Attachments/` and the volume's
**opportunistic** capacity (`volumeAvailableCapacityForOpportunisticUsageKey`), which is
what the system is happy to give something nonessential. `AttachmentFiles.measureStorage()`
measures both.

| Limit | Value | Why |
|---|---|---|
| `AttachmentStorage.totalLimit` | **5 GB**, across every topic | Over 300 files at the largest size a stock server accepts (15 MB), or thousands of photos, and still a small part of a phone. A flood that reaches it costs the reader new automatic downloads, not their storage |
| `AttachmentStorage.freeSpaceFloor` | **1 GB** left free | A flood under the total still can't take the last of a nearly full phone. The store, the extension and other apps need it more than an attachment nobody asked for |

**One check, in `AttachmentPolicy.decide`, with no default.** `storage` is a required
parameter, so neither caller (and no new one) can download without passing it. The
audit's X-ce32bced31 was the extension: a fix in the sweep alone wouldn't have reached it.
An automatic download is skipped when the declared size (or one byte, when there's none)
doesn't fit under the total, `.storageLimitReached`, or above the floor, `.lowOnSpace`.
Otherwise **the cap is lowered to the room left**, so a file with no size or a lying one
stops there while it streams. The reader's own size limit is checked first, so a file
that's over it still says so.

**A tap overrides both**, as it overrides the policy, the size limit and the external
rule: the reader chose that file. It's still bounded by its declared size and the 1 GB
ceiling (#48).

**Not a setting.** The issue asked for a bound, and a fixed one is one less thing to
explain. A reader who reaches 5 GB legitimately (a camera topic kept forever) sees
"Attachments on this device have reached Pondping's 5 GB limit. A shorter attachment
retention setting frees room." on the detail, and the Storage footer names the limit. If
that turns out to bite, a picker beside Size Limit is the next step; it would need
mirroring to the extension through `ExtensionPreferences`.

**A total, and since #126 a share of it for each topic** (`82-attachment-shares.md`). This first said a
total was enough, because a full one "costs taps, not data". That was wrong: ntfy drops a file after
three hours by default, and expiry is checked before a tap, so a file skipped for being over the
total is usually lost. No topic starts an automatic download once it holds more than half
(`AttachmentStorage.topicLimit`): one constant, no setting.

**Measuring.**

- The app's sweep measures once a pass, off the main actor (`@concurrent`), and counts
  each kept file against that (`AttachmentStorage.adding`) rather than walking the folder
  for every file. `AttachmentDownloader.storage` keeps the last measurement for the
  detail's status, so a draw never walks the folder. Until the first sweep it's room for
  anything.
- The extension decides first with room for anything, and walks the folder only for a
  file it would otherwise fetch. The walk drains an autorelease pool per file, so
  thousands of files after a flood don't grow the extension's memory (about 24 MB, #24).
- The app and the extension don't tell each other what they kept or have under way, so each
  can overshoot by the other's (`82-attachment-shares.md`). Since #126 the pushes of one
  extension process do reserve room from each other.
- The capacity is asked of the nearest folder that exists, since a missing path answers
  nothing and `Attachments/` isn't made until the first file. When the volume doesn't say,
  the total is the only check, rather than every download stopping.

A failed fetch over the lowered cap reads "It's larger than your download limit, or than
the room left for attachments."

## Message fields: what a row keeps

`StoredMessageLimits` (`Persistence/Snapshots.swift`), applied in `Message.apply`, which
both the app and the extension write through:

| Field | Kept | When over |
|---|---|---|
| Body | 32 KB of UTF-8, eight times ntfy's default limit | Cut at a character, ending "… (Pondping keeps the first 32 KB of a message.)" |
| Title | 1 KB | Cut at a character |
| Tags | 20, each 128 bytes | Extra tags dropped, long ones cut |
| `click`, `icon`, attachment URL | 4 KB | Dropped, since half a URL goes somewhere else. An attachment whose URL is dropped isn't stored at all |
| Actions | The first 8 (ntfy allows 3), then the leading ones whose JSON fits in 16 KB | Trailing actions dropped. Only the first 8 are ever encoded, so a line of thousands of tiny actions costs a few encodes |
| Attachment name, MIME type | 256 bytes | Name cut, type dropped |
| Message id, sequence id | 64 bytes, not empty | **The message is dropped** in `upsert`: an id is the row's identity, so it isn't cut. ntfy's are 12 characters. Only the length is checked; the characters are made safe where an id goes into a path or a URL |

That bounds a row at about 60 KB, so a topic at the 10,000 cap holds about 600 MB in the
worst case instead of about 10 GB, and a stock server's messages never reach any of the
caps. A per-topic byte budget in `trim` was the alternative the audit offered; it would
cost a size column (a schema change) or a scan, for a bound the field caps already give.

The extension's notification is built from the stored row (`PushHandler.handle`), so it
shows the capped fields; the system cuts a notification's text long before 32 KB anyway.
A pushed message whose id is over 64 bytes isn't stored, so the push keeps the generic
text (`storeFailed`).

## Threat model

Eric approved two additions on #71 (2026-12-18):

- **I16a** (S3): an automatic download, in the app and the extension, fits under the
  total and above the floor, with its cap lowered to the room left; only a tap overrides
  it.
- **G3** gains the field caps and the dropped long ids, with `Message.apply`,
  `StoredMessageLimits` and `upsert` as enforcement.

The tagged tests were checked by breaking each rule:

- With the extension passing room for anything, the field caps off and the id filter
  off, exactly `x_ce32bced31_extension`, `x_6b9b13fe65_capsFields` and
  `x_6b9b13fe65_ids` failed.
- With the room check removed from `AttachmentPolicy.decide`, every I16a test failed.

## Tests

`StorageCapTests`, each named after its finding:

- `f_2ac0667fd0_*`: a full folder skips and a tap still downloads; the sweep counts a
  kept file against the room it measured and stops, newest first, with the detail's
  reason; the folder and the volume are measured; `adding` doesn't overflow.
- `f_e13b5fe0b1_*`: a file that doesn't fit is skipped and the cap is lowered to the
  room left; the free-space floor; unknown free space; which reason wins.
- `x_ce32bced31_*`: the extension skips with no room or low space, caps a file to the
  room, and doesn't walk the folder for a file it wouldn't fetch.
- `x_6b9b13fe65_*`: a 1 MiB message within every cap; ids over 64 bytes dropped;
  ordinary messages unchanged; cuts at a whole character.
