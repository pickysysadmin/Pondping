# A push alerts once, by the reader's current choices (#106)

Written 2026-12-22, from the fourth security audit. All four findings held against the code. Eric
approved the rule below the same day.

**Changed by #119** (`76-alert-record.md`): the record is now one file for each topic, keyed by a hash,
and a message it has forgotten is never critical.

## The rule (F-40de24b780)

The relay is open and doesn't drop a poll ID it has already forwarded (its `docs/decisions.md`), so
anyone who knew a topic's address and a message's ID could sound that message again, critical included.

| Push for a message that | Loudness |
|---|---|
| is new, or stored but unread and not alerted yet | As before |
| has already alerted on this device | Passive and silent, never critical |
| is already read | Passive and silent, never critical |
| updates an earlier one (a new ID) | As before |

- **Stored isn't alerted.** The live stream often stores a message before its push arrives, so being in
  the store can't be what silences it.
- **Read is a deliberate act**, here or on another device. The last-read marker doesn't set it.
- **The record** is `AlertedMessages`: each topic's last 1,000 message ids. The extension claims a
  message just before deciding its loudness, under a lock, so one of several copies is first. One
  server can't silence another's message by reusing its ID. The record outlives a deleted row, and a
  removed topic by 30 days.
- **What counts as alerted.** A message delivered quietly (muted, read, or priority 1–2) or as the generic
  text isn't claimed, so a push after a failed fetch still sounds.
- **A record that can't be read or written** leaves the priority's own loudness, and is never critical.
  Losing an alert is worse than repeating one, and doubt means not critical (`13-critical-alerts.md`).

## Accepted

- A message read on the Mac before the iPhone handles its push is silent on the iPhone, critical or not.
- Anyone who can write to the topic can send a clear that marks a message read. If it lands before
  the push is handled, it silences that alert.
- A message the record has forgotten can sound once more, at its priority's level. **Never critical**: that
  part was accepted here until #119.
- A made-up poll ID still sounds the generic "New message" on an unmuted topic. It's never critical.
  Silencing it would hide real messages while the server can't be reached.

## Read after the fetch (X-eb05e1716b, F-775df0019b)

The server decides how long the fetch takes. The mute state, the message's read state and the critical
opt-in are now read after it, just before the loudness is decided.

`currentSubscriptions()` and `currentMessage(id:)` use a `ModelContext` of their own. The app changes
these rows from another process, and a long-lived context may hand back a row with the values it already
held. That's a precaution: with the store's own context instead, the tests, which use two containers on one
file, still passed.

## The generic text (F-ad3f18cb51)

The relay's payload has a sound. `PushHandler` calls `quietenGeneric` before the fetch when the topic is
muted or the message was read or has alerted, so running out of time is covered too, and checks again when the
fetch or the store fails. Since #138 a stored message of priority 1–2 is
quietened too (`86-audit-6-small-fixes.md`). A push that matches no subscription still sounds: there's no mute state to read.

## Tests

`ReplayedPushTests`, named after the findings, plus `CriticalAlertsTests.repeatNever`.

## Checked on an iPad

2026-12-22, a development build on iPadOS with real pushes through the relay. A temporary UI test watched
SpringBoard for a banner, and the extension's report (`17-extension-memory.md`) showed it ran each time.

| Push | Extension | Banner |
|---|---|---|
| New, priority 4 | `rewritten` | Yes, time-sensitive |
| The same poll ID again | `rewritten` | No |
| Again, with the server refusing the fetch | `generic.fetchFailed` | No |
| A made-up poll ID | Not read | Yes, the generic text |

Not checked on a device: muting or opting out during a fetch, time running out, and critical alerts, which need
the entitlement.
