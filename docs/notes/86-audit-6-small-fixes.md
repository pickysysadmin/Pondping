# Four small fixes from audit 6 (#138)

Written 2026-12-24. All four findings held against the code.

## Mark All as Read (F-0d4ed5c83f)

A load read its rows, then the unread count and the cutoffs. A message stored in between was covered by the
cutoffs and wasn't listed, so confirming marked it read unseen and queued a clear.

**Now the cutoffs come first, then the count, then the rows.** A message that arrives during the load is listed or
not, and stays unread either way. The count comes straight after the cutoffs so that the button's number is what it
marks. A message between those two calls is counted and not marked, until the arrival's own reload. One store call
for all three would mean a search that never lets other work in, which #124 undid.

**Left over, and fixed by #140:** a cutoff is a time, and ntfy's times are whole seconds. A message stored after the cutoffs
were read, with a time no later than the newest one listed in its topic, was still marked. The cutoffs now carry the last row
stored too: see "The last row stored" in `50-mark-all-read-bounds.md`, with the two small exceptions left.

## Path and host override headers (F-0aa33a7b43)

In `56-http-action-confirmation.md`.

## The generic text for a silent message (F-f8520c4759)

`quietenGenericIfNeeded` looked at mute, the alert record and the read state. Priority 1–2 is kept out of the record
on purpose (#119), so a push for such a message, stored and unread, whose fetch failed kept the relay's sound. It
now asks the stored row, with `PushNotificationContent.level`, and the record is left alone.

**Not where critical alerts could apply.** A publisher can flag a priority 1 message critical, and the flag isn't
stored. So where the reader opted the topic in and every other gate passes, the generic text keeps its sound: losing
an alert is worse than a sound too many. It's never critical, so nothing promised in `13-critical-alerts.md` changes.
In a build without `CRITICAL_ALERTS` the exception never applies.

A message that isn't stored yet still sounds the generic text: nothing here knows its priority.

## Import from Account's Subscribe (F-c1f9d2a2c7)

In `56-http-action-confirmation.md`, under Subscribe and Add Server.

## Tests

Named after the findings: `AuditSixSmallTests`, `MessageTextTests`, `ReplayedPushTests` and, on the Mac only,
`LinkSheetClickTests`.
