# Forgetting an alert means quieter, not louder (#119)

Written 2026-12-23, from the fifth security audit. Eric decided the three rules below the same day. They
replace what `67-replayed-pushes.md` accepted: that a message dropped from the record can alert once more
as if it were new.

## Why it came back

#106 kept one list of the last 1,000 messages that alerted. A message not on it was new, so every way of
losing an entry was a way to sound again, critical included. The audit found four, and the work found
four more (marked *). Listing each case would have left the next one open.

## The rules

| The message | Loudness |
|---|---|
| Is on the topic's list, or is read | Passive and silent |
| Isn't on the list, and is at or before the topic's **forgotten-through time** | Its priority's own, **never critical** |
| Isn't on the list, and is later | New: as before, critical if every gate passes |

- **The middle row isn't silent**, because it could be a real message that arrived very late.
- **Once, in practice.** It goes on the list when it sounds, so the next copy is silent. Someone who can name
  over 1,000 unread messages of a topic can cycle them, never critically.
- **A removed topic's record is kept for 30 days**, under a hash.

## What moves the time

Each of these loses the fact that a message alerted or was read, so each moves the time up to it first:

| What's lost | Finding |
|---|---|
| The oldest entry, past 1,000 in a topic | F-59b09e8cb9, F-78dbe143e9 |
| A row the cap trims | X-46b70fe351 |
| A topic or server the reader removes: its rows, tombstones and sync marker | X-d49a274632 |
| *A tombstone dropped past the ceiling of 10,000 | |
| *A row the server deletes in the second it was sent, which leaves no tombstone (I6c) | |
| *A read message, when another version from the same second replaces it: that may be an older one, replayed (F-7f8685f44c) | |
| *A record that can't be decoded: everything up to now | |

Retention, Delete All Read and the reader's own deletes don't: their tombstones and the sync marker keep
those messages out of the store (`49-tombstone-lifecycle.md`). **A new way to delete rows needs one or the
other.** `SwiftDataStore.Trace` makes a bulk delete say which.

- **Recorded first, then deleted**, so stopping in between loses nothing.
- **If it can't be recorded**, a trim waits for the next write. A removal, or the server's delete, goes ahead.

**Accepted:** someone who can write to a topic can keep the time at the present, for example by sending and
deleting a message every second. Messages in those seconds then sound without being critical. They could
already silence any message with a clear (`67-replayed-pushes.md`).

## Which topic

One file for each topic, `AlertRecord/<key>.json` in the App Group. Another topic can't fill it, and the
extension reads one of about 60 KB at most (about 80 KB since #126 added the list of attachments
tried, which changes nothing about how anything sounds, `82-attachment-shares.md`).

**The key isn't the relay's hash**, which the issue proposed. That hash follows the server's reported
`base_url` as written (`29-reported-base-url.md`), so changing it from `https://host` to `https://host/`
or `https://host:443` would have started an empty record. The key hashes the added address's origin, with
the port filled in and no trailing dot. An address whose port can't be read is refused since #121. **Changing how `NtfyServerURL.originString` (`WebOrigin.recordName`) is written forgets
every record.**

## Which time

The stored, limited time (`74-future-times.md`), so one message dated years ahead can't stop a topic's
critical alerts for good.

A message from the future gets a later limited time when it's delivered again, and would pass for new. So
the record also keeps the newest **original** time it has forgotten. It's compared only with messages that
are still from the future, until that time comes. Then it counts like the other. On a device whose clock
is slow, every message is from the future, and new ones still count as new.

Left over: if a server sends one message dated years ahead and another a few minutes ahead, and both are
forgotten, the second can count as new once its time comes. Only that server's own topic is affected.

## What isn't recorded

A message that can't sound: muted, read, or priority 1–2, unless the publisher flagged it critical and
every gate passes.

## Two processes (X-3b2875aee9)

Nobody has shown that the system runs two of these extensions at once, but the app's store writes the
record too now, so it needs a lock between processes anyway. `open` with `O_EXLOCK` on a file of its own:
it holds between threads as well, and goes when the process dies. After a second without it, the message
isn't critical.

The lock is held for one read and one write, never across an `await`. iOS kills an app that's suspended
while holding a lock in a shared container.

## Files, not the App Group defaults

Finding expired records needs a list of them, which `SettingsStoring` can't give, and a file is replaced
whole. I29's rule about launch arguments no longer concerns the record. Another Mac app can't write in the
container (`46-image-depth-and-group-container.md`).

The old list, `ca.pickysysadmin.Pondping.push.alerted`, is neither read nor removed. Only development
builds wrote it. After the update, a message that had already alerted can sound once more.

## Tests

`ReplayedPushTests`, named after the findings. Each fix was undone in turn, and its test failed.
