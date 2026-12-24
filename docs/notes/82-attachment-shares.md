# A share for each topic, and what a replayed push costs (#126)

Written 2026-12-23, from the fifth security audit's findings X-2ce720848d, F-91976316d5,
X-f55c727aee, F-f163a69a70, F-b6845ad9a4 and F-b18fd599c2. The code bore out all six. The last is
still conditional on which image the system decodes, which needs a device.

## Each topic's share (X-2ce720848d)

**No topic starts an automatic download once its folder holds more than half of the total** (Eric,
2026-12-23): `AttachmentStorage.topicLimit`, in `AttachmentPolicy.decide`, so the app and the
extension both apply it. A tap still downloads. One constant and no setting. This changes
`39-storage-caps.md`.

- **It gates the start and doesn't lower the cap**, so a topic ends at most one file over half: 15 MB
  by default, up to 1 GB with No Limit.
- **Two followed topics can still fill the total** between them. The share stops one topic, not one
  publisher who writes to two.
- **Measured in the same walk as the total.** `AttachmentFiles.folderSizes` walks each topic's folder
  once and adds them up, so the extension pays nothing extra for the parts.
- The detail says which limit it was: "This topic's attachments take up more than 2.5 GB, half of
  Pondping's limit, …". The total and the free-space floor are checked first, since they stop
  every topic.

## Room in the extension (F-91976316d5)

`AttachmentReservations.shared` holds what the pushes under way in one process may still write, by
topic. A push takes its hold in the same locked step as its decision, and every way out gives it
back. A kept file turns its hold into a count of what was installed, so a push whose walk of the
folder ran before that file landed still sees it.

**The app and the extension still don't see each other's downloads under way.** Together they can pass
the total, the floor or a topic's share by:

- what the app has under way, which the extension can't see: one download for each server, each at
  most its cap (15 MB by default, up to 1 GB with No Limit);
- what the extension has under way or has just kept, which the app doesn't see until it next
  measures: at most 5 MB for each push.

Taps aren't reserved, as before.

## A repeated push downloads nothing (X-f55c727aee)

The relay forwards a poll ID as often as it's asked (`67-replayed-pushes.md`). A file that wasn't
kept was downloaded again each time.

**Repeated means an earlier push already got as far as this message's attachment**, recorded by
`AlertedMessages.claimAttachment` in the topic's record. Not the loudness claim: a muted, read or
priority 1–2 message is never claimed (`76-alert-record.md`), so its replays would have gone on
downloading, and a message read elsewhere would have lost its file on its first push. An update has a
new id, so it isn't a repeat.

- A file that was kept is still returned, so a repeat shows its image.
- **The app's sweep is unaffected** and takes what the first push didn't get.
- 1,000 ids a topic. A record that can't be read or written means the push downloads.
- Claimed once the message is stored, before the policy and the fetch. A push that ran out of time,
  or waited for Wi-Fi, isn't tried again by a later copy; the sweep gets it.

## Names that install

The finding blamed bytes. Measured on macOS 27.3, two things are refused, both counted on the name
**decomposed**, which is how it's written: more than 255 UTF-16 units, and 32 or more combining marks
in a row (`48-attachment-leftovers.md` said over a hundred). Every alphanumeric scalar installs on
its own (143,912 tried).

So `safeFileName` decomposes, cuts a run of marks at 16, keeps at most 120 characters and 200 UTF-8
bytes (never fewer than the units) with the extension, and cuts between characters. One character too
big by itself (Hangul jamo join without end) is cut between scalars. A Korean name is cut at about 22
syllables. Names already stored aren't touched: a stored path is used as it is.

## Failures forgotten (F-f163a69a70)

`failedAutomatically` and `activity` were only cleared by a preference change. The downloader now asks
the store which of the messages it remembers are still there (`existingMessageIDs`), and drops the
rest: after a removal, at the start of every sweep (an update takes a row with no removal), and when a
download ends in failure. Asking, rather than being told what went, means a new way of deleting can't
be forgotten. A message still there keeps its failure, so there's no retry loop.

## Accept-Language (F-b6845ad9a4)

Attachment requests send `Accept-Language: *`, as relay requests do (#73). On the reader's own server
too: it reads no language. Checked on the wire on the simulator, on the first request and after a
redirect to another port.

## Images on a notification (F-b18fd599c2)

A file stays off a notification if **any** image in it is over the pixel limit, or it holds more than
1,000 (`isRefusedForNotification`). Nothing is decoded. The app's own drawing still checks image 0,
which is the one it draws. A longer animation is still kept, and only loses its preview.

**Not confirmed:** that the system would decode anything but image 0.

Measured on macOS 27.3:

- The first header read of a file parses all of it; the image count costs nothing after that.
  `CGImageSourceGetPrimaryImageIndex` doesn't come free, so it isn't called.
- Reading 1,000 headers adds about 4 MB.
- **Not fixed here:** a 4.6 MB GIF claiming 200,000 one-pixel frames costs about 35 MB at the first
  header read, which `isRefused` already did before this. The extension has about 24 MB, so such a
  file may end it, leaving the notification without its image or unrewritten. Not tried on a device (#131).

## Tests

`AttachmentShareTests`, named after the findings. The wire test is iOS only, like
`HTTPActionWireTests`.
