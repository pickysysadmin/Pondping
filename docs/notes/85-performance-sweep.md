# Performance sweep on an iPad and a Mac (#132)

Measured on 2026-12-24 with a Release build on an iPad Air (5th generation, M1), iPadOS 27.3.1, over USB,
against three throwaway ntfy servers with their rate limits lifted. The largest store held 41,073 messages in
65 topics, one of them with 10,000. **One stutter was worth fixing, and one limit was added.** The rest was fine.

## Figures

The display ran at 60 frames a second. "Late" frames stayed up longer than one refresh.

| What | Result |
|---|---|
| Cold launch, empty store | First frame 0.3 s after the process starts |
| Cold launch, 41,073 messages | First frame about 0.3 s, rows by about 1.1 s at most |
| Scrolling 10,000 messages | 1,307 of 1,333 frames on time, no hitches |
| Scrolling 1,000 markdown messages | 779 of 798 on time, 1 hitch of one frame |
| Scrolling 60 images | 931 of 985 on time, no hitches; 9 frames took 4 to 10 refreshes |
| Opening a long markdown message, a 5000 × 4000 image | No block seen |
| Opening a 900-cell table | One block of 0.37 s |
| Switching topics, and searching 10,000 messages while typing | No block of 60 ms or more |
| First catch-up, 21,073 messages in 25 topics | No hangs, 87 MB at most |
| Reopening to 11,559 new messages in 60 topics on 3 servers, while scrolling | All in within about 14 s, 7 frames of 4 or more refreshes, 62 MB at most |
| 40 live messages a second while scrolling | See below |
| Mark All as Read, 10,000 and then 31,068 | 3.2 s and 8.3 s of work off the main thread; 2 hitches and none while scrolling |
| Unsubscribing from the 10,000-message topic | 1 hitch of 50 ms |
| Pruning about 21,000 messages | 1 hitch of 17 ms |
| Memory over a long session, opening 18 images | Steady at 77 to 83 MB |
| Idle in front, three streams open, 60 s | 0.0% CPU, 36 MB, no disk writes |

**On the Mac** (MacBook Air, Mac16,12, M4, macOS 27.3), also a Release build. The store's Mac figures are in note 16.

| What | Result |
|---|---|
| Scrolling the UI tests' 10,000-message topic, 12 s | 1 hitch, of 83 ms |
| Idle in front, one server's stream open, 60 s | 0.0% CPU, 59 MB; 191 bytes in and 52 out over 55 s |
| Idle with the window closed, 60 s | 0.0% CPU, 58 MB. There's no stream then, by design (`21-mac-login-and-menu-bar.md`) |

**Not measured:** VoiceOver on a message with many links, network bytes on the iPad while idle, and an iPhone.

## The list built every loaded row on each reload

`groupRows` had an `if` for the last-read divider around each row. A row could then be one view or two, and
SwiftUI has to know how many rows a list has, so it built all of them (500 a page) on every reload to count them.
Live messages reload the list up to four times a second (#105).

The divider is now drawn between two runs of rows (`MessageGroup.runs`), so each row is exactly one view. The
same scroll, with 40 messages a second arriving:

| | Before (2 runs) | After (2 runs) |
|---|---|---|
| Frames that took 4 to 10 refreshes | 28, 24 | 5, 7 |
| Building rows, main thread | 1.1 s | 0.15 s |
| Hitches | 32, 30, up to 133 ms | 33, 36, most of them 33 to 50 ms |

The hitches that remain are UIKit sizing and drawing the new rows, about once a reload. Accepted: 40 messages
a second is a flood, and without it the same scroll had none.

- **Keep `rowView` exactly one view.** An `if` without an `else`, or two views side by side, brings this back.
  `MessageListRowTests` hosts the real list and counts: 402 rows built for one new message in 401 with the
  `if`, and it fails past 200.
- Without a divider, the rows stay in the run they'll be in once an older page brings it, so they don't move
  between the two.

## A message offers its first 1,000 links

Links in one `Text` cost layout on the main thread:

| Links | 500 | 750 | 1,000 | 2,000 | 4,000 |
|---|---|---|---|---|---|
| iPad | 16 ms | 25 ms | 30 ms | 59 ms | 118 ms |

On a Mac, 1,000 took 0.11 s and 4,000 took 1.4 s (`77-markdown-columns.md`). Eric's decision was a limit between
500 and 1,000 for each body, timed on a device first. It's **1,000** (`MarkdownDocument.maxLinks`), because
nothing on the iPad argued for less. A stock server's 4 KB body can't hold that many.

- The limit is for the whole body, in reading order, so spreading links over paragraphs doesn't get past it.
- Past it the words stay and can't be tapped. Copy Message still has every address.
- **For a `[text](url)` link past the limit, the address no longer shows anywhere in the message.**

## Accepted

- **The wide table's 0.37 s.** It's just under the 1,000 texts #104 allows, once, on the reader's tap.
- **Mark All as Read** is still row by row (note 16), but nothing waits for it.
- **`sequenceID` still has no index.** The 0.25 s (#124) needs 10,000 rows sharing one sequence, and it's off
  the main thread. It wasn't timed on the iPad. An index needs a migration, and nothing here called for one.
- **CPU for about 20 s after a first catch-up** (about 40%), from reloads as 60 images download, already limited
  to four a second (#105).
- **Read sync after a huge Mark All as Read** held about 40% CPU until 41,000 clears were sent, about 13 a
  second. ntfy's default limit is one request every 5 seconds, so a stock server never gets near that. Each clear
  came back on the stream and reloaded the panes though nothing changed. *Fixed in #136, see below.*

## A clear that marks nothing no longer reloads (#136)

`markRead(clearedAt:subscriptionID:)` says whether it marked a row, and a live clear that didn't is applied
without a reload (`19-read-sync.md`). Measured on 2026-12-24 on the iPhone 17 simulator, with 1,500 read
messages in one open topic and 13 clears a second replayed for 25 s, one run each:

| | Before | After |
|---|---|---|
| App CPU | 7.6% | 3.7% |
| Idle, just before | 0.2% | 0.0% |

What's left is receiving and applying the clears. The iPad's 40% wasn't measured again: it had 41,073 messages
in 65 topics, and was sending the clears too.

## For the next device measurement

- **Check that the new build is on the device.** `xcodebuild test-without-building` didn't install the rebuilt
  app, and one "after" run measured the old code. Use `devicectl device install app` and look for a new
  container path or process ID.
- **Look at the screen after each run.** One burst run dragged on the keyboard instead of the list.
- XCUITest's snapshots block the main thread for 45 to 60 ms at a time, and for seconds with a link-heavy
  message open. A run without the burst is the control.
- Time Profiler with the Display and Hitches instruments saves in seconds. The Animation Hitches template
  recorded 5.8 GB in 16 seconds.
- Spread seeded messages over time. ntfy returns everything from the last message's own second, so thousands in
  one second are fetched again at every launch.
- `lsof` doesn't show the Mac app's connections, which run in user space. `nettop -p <pid>` does.
- After Mark All as Read, wait for the clears to go out before measuring idle.
