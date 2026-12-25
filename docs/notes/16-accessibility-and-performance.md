# Accessibility and performance (#17)

#17 was the release-quality pass. Its two acceptance criteria were a clean Accessibility
Inspector audit and performance tests with recorded baselines. Both are now tests, not
one-off checks:

| Suite | What it checks |
|---|---|
| `PondpingUITests/AccessibilityTests` | Xcode's accessibility audit on every screen, at the default text size and at AX5, plus the labels the audit can't judge |
| `PondpingTests/PerformanceTests` | Every store query and the list's row building against a 10,000-message topic in an on-disk store, against per-platform baselines |
| `PondpingUITests/PerformanceTests` | Opening, scrolling, switching to and reading from that topic in the running app |
| `PondpingTests/CoalescedReloadTests` | The reload coalescing that streaming now relies on |

`ONLY=` in `scripts/run-tests.sh` runs one class or test, for example
`ONLY=PondpingUITests/AccessibilityTests scripts/run-tests.sh ui ipad`. `GENTLE=1` skips
both `PerformanceTests` classes, because their budgets assume a machine at full speed.

## The audit as a test

`XCUIApplication.performAccessibilityAudit()` is the audit Accessibility Inspector runs,
driven from XCUITest. `AccessibilityTests` runs it on the sidebar, the message list, the
detail, Settings, the empty sidebar, Add Server, Instant Push, Subscribe and the
welcome. On iOS it runs each one twice, at the default size and at AX5
(`UITest.largestTextSize`, a launch argument so a failed run can't leave the simulator at
that size). The Mac has no Dynamic Type, so it runs once.

Every issue on a screen is collected before the test fails, so one run lists all of them.
A screen with issues attaches a screenshot to the result bundle
(`xcrun xcresulttool export attachments`). The first iPhone run reported 70 issues and
the first iPad run 64. Both now pass.

### How the audit is run

- **Dynamic Type only at AX5.** At the default size the audit called system `Form`
  headers and footers, whose fonts are plain text styles, "partially unsupported", and
  stopped at AX5. AX5 is where text that doesn't grow would show.
- **Contrast in a pass of its own.** In a pass of every type, contrast issues came back
  as a bare `SwiftUI.AccessibilityNode` with no element. On their own they carry the
  element and its frame, which is what made them possible to place.

### What was fixed

- **Greys.** `secondaryText` was 4.3:1 on the sidebar and `tertiaryText` 2.9:1 on white
  (Pondscroll's values). Every text colour in `Palette` now clears 4.5:1 on the
  background, the sidebar and `selection`, in both appearances. Tertiary is now barely
  lighter than secondary, because the 4.5:1 floor leaves no room for a third grey.
- **The accent and the priority badge.** The accent red was 4.4:1 on white, and the badge
  used the system red and orange, which are 3.6:1 and 2.2:1, for a caption-sized glyph.
  All three are now custom adaptive colours above 4.5:1, including on the sticky row.
- **Fonts with a text style.** `ListTypography` scaled `Font.system(size:)` by a
  `@ScaledMetric` multiplier. That scaled correctly, but the font carries no text style,
  so the audit called every list and detail font "partially unsupported". On iOS each
  role is now `UIFontMetrics(forTextStyle:)` applied to the same base size, from the
  environment's `dynamicTypeSize`. An experiment settled it: a `UIFontMetrics` font and a
  plain text style both passed, and the old font failed. The Mac keeps
  `Font.system(size:)`.
- **Hit areas.** The sidebar's per-server "…" menu and the Settings server row's bolt
  and trash buttons were bare glyphs of about 22 points. They're now 44 points
  (`Metrics.tapTarget`).
- **Labels.** The server header reads "Server ntfy.sh, Live". A bare "ntfy.sh" is what
  the audit calls a label that isn't human-readable. Add Server's address field has an
  explicit label, because `labelsHidden()` took it out of the tree on iOS 27.
- **The iPad sidebar at AX5.** At 280 points, every name was cut to a few letters
  ("Ba…"), and the monogram's letter outgrew its fixed tile and spilled over the name.
  At the accessibility sizes the column now takes its maximum width, names wrap instead
  of truncating, and the monogram is left out. It's hidden from VoiceOver anyway.

`AccentColor` was briefly a deeper blue, then reverted: the flagged blue buttons turned
out to be disabled ones (see below). On the Mac, an `AccentColor` would also override
the user's own accent colour.

### What the audit gets wrong, and why each exemption is safe

`AccessibilityTests.exemption(for:in:sheet:largestText:)` waves through these cases. It
prints every exempt issue with its reason, so a run shows what was let through. Each
case was checked against a screenshot of the screen it came from:

| Exemption | Evidence |
|---|---|
| Contrast "nearly passed" | A warning band, not a failure. It lands on the system's grouped-form header and footer greys, which Increase Contrast darkens |
| Contrast on a disabled control | WCAG 1.4.3 exempts inactive controls. Add before an address is typed, Reset at the defaults, Test Connection |
| Contrast and Dynamic Type on navigation-bar buttons | iOS 27 draws Cancel as black text on a white Liquid Glass capsule, which plainly passes. The bar caps its text size by design and offers the Large Content Viewer |
| Contrast under the floating bottom bar | Rows scroll under its glass by design. The same list scrolled, and a six-message list that never reaches the bar, both pass |
| Contrast behind a sheet | The list behind a sheet is dimmed on purpose |
| Contrast under the iPad's glass sidebar | Sampled from the audit's own screenshot, the flagged sidebar text is 4.7:1 to 16:1, and the flagged "TODAY" header's frame runs on under the glass, where there's no text. The iPhone audits the same views at full width |
| "Potentially inaccessible text" behind an iPad sheet | A form sheet leaves the panes visible and dimmed, and a modal sheet takes them out of the tree on purpose. iPhone sheets cover the screen, so the iPhone stays strict |
| "May be clipped at larger Dynamic Type sizes", at the default size | A prediction. The AX5 run of the same screen tests it |
| Text clipped on `addServer.address` and `sidebar.noInstantPush` | Both draw in full at the default size and at AX5. The flag survived every change tried: a 44-point field, padding, a fixed-size text, the text as its own element. The address placeholder uses under half the field's width at the default size |
| Text clipped or Dynamic Type unsupported, with no element, on Usage by Topic, iPad only, AX5 only, at most two of each (#128, #141) | Only when a second audit of the same page doesn't repeat it. The hosts are drawn whole and grow at every size. Details below |

### Usage by Topic on the iPad (#128)

The AX5 run reported two "Text clipped" issues with no element on this page, on the iPad
only. They're the two hosts on screen. Nothing is cut off: screenshots at each scroll
position, down to the footer, show every row whole.

- Both flags went when the host was replaced with `x`, or had its port removed.
- They stayed with `fixedSize`, with a plain `VStack` in place of `LabeledContent`, and
  with a zero-width space after the colon, which keeps the port whole on the second line.
- A made-up host that wraps to four lines wasn't flagged.
- The count varied between one and two for the same screen.

So it's a false report, and no layout tried both kept the text at its size and passed.

**The exemption can't be matched to an element**, so it's bound by screen (`sheet`), device
(a regular-width iOS), size (AX5) and count. A third issue fails, and so does any on
another screen. Since #141 it also has to be gone on a second audit.

**The audit is no guard for these rows.** Two plants, each run on iPhone and iPad with the
audit: the summary squeezed into a 20-point clipped frame, and the host limited to one
line. All four runs passed. A change to this page's rows has to be looked at.

### Usage by Topic's reports go away on a second audit (#141)

The same page sometimes failed with two "Dynamic Type font sizes are unsupported", with no
element, beside one "Text clipped". That's a false report too:

- The audit steps the app through the text sizes, about a quarter of a second each. The
  failed run's screen recording shows all the text on the page growing at every step.
- Opened again and again in one launch, the page gave it in 1 of 6 openings, and without
  #134's zero-width space on the 4th. So it isn't rare, needs no full run, and isn't #134's.
- **Only the first audit after the page opens reports anything**, clipped or Dynamic Type.
  All 61 repeat audits of the page as it stood were clean.

Why the first one differs wasn't found. A guess: the row changes from side by side to stacked
between sizes, so the audit loses the text it was measuring.

So when the first audit gives one of these, `AccessibilityTests.audit` runs a second straight
away and fails what repeats. #128's clipped reports are held to the same rule, which is
stricter than before.

**An issue that names its element fails at once, on either audit.** A host planted with a
fixed 17-point font was reported with its element, but in only 1 of 6 audits. Asking for
every issue twice would have hidden it. It also means one green run doesn't prove that this
page's text grows: look at it.

### A port that wraps stays whole (#134)

The host on that page used to split as `:844` / `3`, which reads as port 844. Text breaks a
long address wherever the line ends, so any address with a port could do it at the largest
text size. `WebOrigin.breakingBeforePort` puts a zero-width space between the last colon and
the port. It goes only into the `Text`: VoiceOver's label, identifiers, copying and
comparisons keep the plain address. The app chooses the place, never the server (G5).

**The `Text` needs its own plain label**, even inside an element that ignores its children.
Without one, the audit still saw the sidebar's text, with the break in its label, and
reported it as clipped on both devices, though it was drawn whole. With
`.accessibilityLabel(section.host)` the audit passes. Usage by Topic's reports (#128, #141)
name no element, and come with or without the break.

"Before" was seen on an iPhone simulator at AX5, and "Now" on iPhone and iPad:

| Where | Before | Now |
|---|---|---|
| Usage by Topic | split on the iPad (#128) | whole |
| The sidebar's server header | `:84` / `43` | whole |
| Add Server's "Connects to" | `:8` / `443` for `nas.example:8443` | whole |
| The `http` confirmation | `:6` / `5535` | whole |
| Settings' server row | one line, cut in the middle (`ntfy…43`) | unchanged |
| "Remove … ?" | didn't split for the fixture's host | unchanged |

**Left alone:** the "Remove … ?" dialogs, and sentences with an address in them (an external
attachment's host, a refused redirect, Subscribe's paste message). They could still split at
an unlucky width. A system dialog's title has no separate label, so the break would be in
what VoiceOver gets.

The hyphen iOS adds where a host wraps (`ex-` / `ample`) is still open (`56`, `78`).

### The message list and the time of day (#128)

`testMainScreensPassTheAuditAtTheLargestTextSize` failed on iPhone with "[message list]
Text clipped, no element" when run shortly after midnight. The fixture dates messages two
hours apart counting back from launch, so the list then read TODAY, one row, YESTERDAY,
and every later row sat lower. Dated that way on purpose, the list was flagged in 10 of 10
audits, and dated so that one day fills the screen, in 0 of 10.

No reader saw cut-off text: scrolled through at AX5, every row and heading reads in full.
The only cuts are rows passing under the bars, and the "…" that limits a row's title and
preview. The flag follows where rows happen to sit. The one-day list was flagged too once
scrolled, and the audit call itself moves the list. Which text it meant was never found.

So the audit pins the dates instead of exempting anything:
`-PondpingUITestFixtureSinceMidnight 0` dates the fixture back from last midnight
(`UITestFixture.clock`), and the audit checks the first heading says YESTERDAY. `60` gives
the after-midnight list at any time of day, to reproduce it. The app's own clock is
untouched. `UITestFixtureTests.pinnedClockKeepsTheDays` pins the grouping. Only the audit
pins its dates; the other UI tests still date from launch.

The audit therefore no longer covers a list with two headings on screen. It never did
reliably: that depended on when it ran.

### The Mac: every check, since #22

The Mac's audit has checks iOS doesn't run. With all of them on, #17's first Mac run
reported 49 to 101 issues a screen, so #17 ran the Mac on contrast, hit areas and element
descriptions only. #22 turned every check back on (`XCUIAccessibilityAuditType.all`), and
the Mac's suite is clean.

**What #22 found by listening, not by auditing.** The audit's "Unknown role" was the
symptom. The bug was that VoiceOver couldn't read the message list at all, for three
reasons, each found by driving VoiceOver from a script (see "Checking VoiceOver from a
script" below):

1. **Selecting a row opened it.** A Mac `List(selection:)` of `NavigationLink`s opens
   the row that gets selected, and VoiceOver selects the row its cursor moves to. Moving
   into the list opened the first message, which covered the list. The arrow keys did
   the same. On the Mac a row is now a plain `Button` that pushes the message
   (`MessageListView.rowLink`), and the list has no selection. A click or VO-Space opens a
   message, and Next and Previous Message (⌥⌘↓ and ⌥⌘↑) are the keyboard's way through.
2. **Date headers trapped the cursor.** AppKit floats a `List`'s section headers in a view
   hung off the scroll view, so a heading's accessibility parent was the wrong element.
   VoiceOver landed on TODAY and could move neither on nor back. On the Mac the date is
   now the first row of its section, not its header. The cost is that dates don't stick
   to the top while scrolling.
3. **VO-Space marked a row read.** AppKit made the row's swipe action the cell's default
   action. The swipe is iOS-only now. The context menu, Mark as Read (⇧⌘U) and the row's
   accessibility action still toggle it on the Mac.

The roles: an element made with `.accessibilityElement(children: .ignore)` has no AppKit
role (`AXUnknown`), and VoiceOver skips it. Sidebar rows, the empty sidebar's note, a
server's problem, the last-read divider and the Usage by Topic rows are
`.isStaticText`. Message rows are buttons. A trait set inside a `NavigationLink`'s label
is dropped, so the button had to replace the link.

**Links in a message body.** SwiftUI gives a link inside a `Text` no action on the Mac,
and VoiceOver read "See the log." as plain words. Every body `Text` with links now
carries one "Open …" accessibility action per link (`LinkAccessibilityActions`), for its first 50 links
since #120.
VoiceOver says "actions available", and VO-Space opens the link.

**Listened to on 2026-12-13**, with VoiceOver driven by script on Eric's Mac (macOS 27):
from the sidebar into the list, row by row down past YESTERDAY to "New since you last
read, above" and back up to the title. Every row read as one line ending in "unread
button" or "read button". VO-Space opened a message, and in the message VO-Space on the
body opened the "log" link in the browser.

The Mac-only exemptions:

| Exemption | Evidence |
|---|---|
| Contrast on eight named elements (`macContrastChecked`) | Sampled from the audit's own screenshots: 5.0:1 to 12.9:1. #22 added the muted CI row (title 11.9:1, bell 5.5:1, count 5.3:1), which the audit only checks now that it's static text, and the push check's footer (6.4:1). #63 follow-up (2026-12-19): Usage by Topic's last row, `quiet-topic` (name 11.2:1, host and count 5.0:1 on (38, 38, 38), the same as the rows above it, which pass). It failed only once the page's "‹ Settings" button moved the rows down 44 points: removing the button passed, and a top `safeAreaInset` in place of the `VStack` left the row where it was and still failed |
| No description on a group, scroll view, outline or table, or the toolbar's "more toolbar items" | SwiftUI's containers, with nothing to describe |
| "Action is missing" on a menu button or pop-up button (the Add menu, the Sign-in picker) | SwiftUI doesn't expose `AXShowMenu`. `AXPress`, which is VO-Space, opens both menus, checked through the accessibility API. `.accessibilityAction(.showMenu)` makes the action appear, but nothing in SwiftUI can open a `Menu` from code, so it would do nothing. A `Menu` with a `primaryAction` became an `AXPopUpButton` with the same gap |
| "Action is missing" on a link | The in-text link above. Its text carries the actions |
| "Parent/Child mismatch" with no element | Nodes with no attributes at all, not even a role, in a `List`'s recycled row hosting views. Nothing VoiceOver can land on |
| Contrast on an element outside the Settings window and inside its frame ("behind the Settings window", #75) | The audit measures the screenshot, so a sidebar row under Settings' title bar was measured against Settings. The same row uncovered only "nearly passed" in the same run. Elements with no identifier stay checked. Details in `22-mac-ui-suite.md` |

One mismatch with an element remains in the tree and the audit doesn't report it: the
message list's first row holds an empty hosting view whose parent is the scroll view.
VoiceOver passes it without stopping.

### Checking VoiceOver from a script

VoiceOver can be driven with AppleScript once "Allow VoiceOver to be controlled with
AppleScript" is on in VoiceOver Utility › General:

```sh
osascript -e 'tell application "VoiceOver" to tell vo cursor to move right'  # or left, up, down
osascript -e 'tell application "VoiceOver" to tell vo cursor to move into item'
osascript -e 'tell application "VoiceOver" to tell vo cursor to perform action'  # VO-Space
osascript -e 'tell application "VoiceOver" to get content of last phrase'  # what it said
```

`scripts/accessibility/` has the helpers #22 used: `vo.sh` steps VoiceOver and prints
what it says after each step, and `ax-tree.swift` prints an app's accessibility tree
with roles, actions and the parent mismatches that trapped VoiceOver. Both need the
terminal to have the Accessibility permission. Run the Debug build with the UI-test
fixture (`-PondpingUITesting -PondpingUITestFixture -PondpingUITestFixtureLastRead`) so
there's something to read.

Two real Mac findings were fixed. The text size readout said "Text size 17", which
repeats its role ("text"), and is now "Font size 17". And Subscribe's footer example,
"https://ntfy.example.com/mytopic", was a live link to ntfy.example.com: a `Text` built
from a localized key turns URLs into links. It's now `Text(verbatim:)`. The toolbar's
Add menu also has an explicit label. On the Mac a menu button reports its name as its
`title`, which the label test accepts.

An exemption is narrow by design: by audit type, by element type, by where the element
is, and in two cases by identifier. A new screen gets no exemption it hasn't earned.

### Not covered by the audit

The audit can't judge what VoiceOver sounds like in use. The notes asked these to be
checked with the rotor, and they still need a person with VoiceOver on a device:

- the last-read divider ("New since you last read, above/below", #8),
- the text size steppers ("Text size 17", #9),
- the Usage by Topic rows (#11),
- the order of the welcome's points and the push check's result (#13),
- VoiceOver and Full Keyboard Access in the Mac menus, and the iPad's menus with a
  hardware keyboard (#16). The Mac menus are part of #18's check before release.

**Listened to on 2026-11-30.** On Eric's iPhone, VoiceOver reads the screen, and each
message row reads as one sentence. On the Mac the message list couldn't be navigated at
all. #22 fixed that (above), and the Mac's list was listened to again on 2026-12-13.

`AccessibilityTests` does assert what can be asserted: that a message row speaks as one
line ending in its read state, and that every icon-only button has a label.

## Performance

### The store, with 10,000 messages

`PondpingTests/PerformanceTests` seeds an on-disk store (the app's store is a file, and
SQLite's index use is what's being measured) with one 10,000-message topic and four
250-message topics. A quarter of the messages are read, every fifth is markdown, and
there's a mix of priorities and tags. It then times each query as the median of seven
runs after a warm-up.

A measurement fails past **four times its baseline**, with a 25 ms floor below which
nothing fails. That's loose enough for a hot machine and tight enough to catch a query
that stopped using an index, a fetch that stopped being limited, or a per-row parse that
came back. Every run prints its numbers against the baselines.

Baselines, taken 2026-11-30 on the development MacBook Air:

| Measurement | iPhone 17 simulator | Mac |
|---|---|---|
| Seed 10,000 messages (500-message batches) | 2.3 s | 1.75 s |
| Unread counts | 1.2 ms | 0.9 ms |
| Topic page (500 rows) | 28 ms | 24 ms |
| Unread page, all topics (500 rows) | 13 ms | 14 ms |
| Newest message | 2.2 ms | 0.8 ms |
| Search a topic (in memory, #7) | 160 ms | 137 ms |
| Message counts (Settings) | 0.5 ms | 0.5 ms |
| Build and group 500 rows (markdown parse) | 21 ms | 19 ms |
| **Reload both panes** | 45 ms | 46 ms |
| Stream 10 new messages | 3.1 ms | 2.7 ms |
| Open a message | 1.8 ms | 1.3 ms |
| Mark 7,500 read | 2.4 s | 2.5 s |

**Again on 2026-12-24 (#132),** on the same kind of machine: a MacBook Air (Mac16,12, M4), macOS 27.3, after the
security fixes changed the store, sync and the list. The baselines and budgets stay as they were.

| Measurement | iPhone 17 simulator | Mac |
|---|---|---|
| Seed 10,000 messages (500-message batches) | 2.05 s | 2.37 s |
| Unread counts | 0.9 ms | 0.9 ms |
| Topic page (500 rows) | 25 ms | 26 ms |
| Unread page, all topics (500 rows) | 14 ms | 15 ms |
| Newest message | 1.3 ms | 0.9 ms |
| Search a topic (in pages since #124) | 58 ms | 61 ms |
| Message counts (Settings) | 0.5 ms | 0.5 ms |
| Build and group 500 rows (markdown parse) | 26 ms | 28 ms |
| **Reload both panes** | 31 ms | 31 ms |
| Load an older page (#23) | 71 ms | 73 ms |
| Reload 4 pages (2,000 rows, #23) | 78 ms | 83 ms |
| Stream 10 new messages | 4.8 ms | 4.1 ms |
| Open a message | 2.4 ms | 1.9 ms |
| Mark 7,500 read | 1.8 s | 2.0 s |

**On a real device,** an iPad Air (5th generation) on iPadOS 27.3.1: launch, scrolling, catch-up, bulk actions,
memory and idle are in `85-performance-sweep.md`.

To retake them, run `scripts/run-tests.sh unit` and `unit mac` on a cool machine. Copy
the printed `[Pondping perf]` lines into `Budget.iOS` and `Budget.mac`, and update this
table.

What the numbers say:

- **Unread counts stay fast.** About a millisecond with 10,000 messages: one indexed
  `fetchCount` per topic (Pondscroll #89's lesson, already in place).
- **The list is bounded.** A load fetches 500 rows (`MessageListModel.fetchLimit`; per
  page since #23, see `23-message-paging.md`), so
  the page and the row building cost the same whatever the topic's size. #7's note asked
  for the markdown parse to be measured: 21 ms for 500 rows, a fifth of them markdown.
- **Mark all read is the slow one**, at 2.4 s for 7,500 messages. It runs on the store
  actor, off the main thread, and the list reloads when it's done. SwiftData has no batch
  update, so it's row by row. Recorded as the baseline rather than fixed.
- **Search** scans the topic in memory (#7's decision), so it grows with the topic: 160 ms
  at 10,000, behind the 250 ms debounce.

### Streaming: a burst cost a reload per message

Every store change runs the app's reload: the sidebar's counts, the open list's
500-row page and rows, the badge, and the relay's hash set. A live stream awaited that
reload after every message before applying the next one. That's 45 ms with a large topic
open, so a burst of 100 messages was 100 full reloads back to back, about 4.5 s of work.
Streaming many topics shares one connection per server (#6), so the burst is the cost
that grows, not the connection.

Now the reload is a `CoalescedReload`. One runs at a time, and the changes that arrive
during it share the next one. A caller that awaits it still returns only after a reload
that started after its call, so anything that writes and then awaits still sees its
write. The stream no longer waits: it applies the next message while the panes reload. A
burst now costs the reload that was running plus one more. `CoalescedReloadTests` pins
both halves.

The connection side was already economical: one stream per server, ntfy's 45-second
keepalive, a 90-second idle timeout, exponential backoff capped at 60 seconds, and every
stream closed when the app leaves the foreground (iOS) (#6).

### The UI, with 10,000 messages

`-PondpingUITestFixtureLarge` adds "Firehose", 10,000 messages two hours apart with no
attachments, so the downloader queues nothing while a test is timing the list.
`PondpingUITests/PerformanceTests`, adapted from Pondscroll's, times opening it,
scrolling twelve swipes each way, switching between it, Unread and a small topic, and
four message round trips. These are tripwires with generous ceilings, not frame rates:
a synthesized gesture costs more in the harness than the app spends drawing.

Baselines, per operation:

| Operation | iPhone 17 | iPad Pro 11-inch (M5) | Mac |
|---|---|---|---|
| Open the large topic | 3.1 s | 3.1 s | 8.3 s |
| A swipe down / up | 2.6 / 2.6 s | 2.7 / 2.7 s | 0.54 / 0.48 s |
| A scope switch | 5.9 s | 3.1 s | 7.0 s |
| A message round trip | 6.0 s | 6.6 s | 9.8 s |

Pondscroll measured the same shape of numbers for 120 articles (a swipe 2.7 s on an
iPhone simulator, a round trip 6.7 s), which is the point: at 10,000 messages the cost
is the harness's, not the list's, because a load is still a 500-row page.

The ceilings are 15 s to open, 5 s a swipe, 10 s a switch and 15 s a round trip. The
Mac's switch and round trip are the closest to theirs. Most of that is the harness:
each step waits on an accessibility snapshot of a window with hundreds of rows, and on
macOS 27 a snapshot is slow (#16 measured about 20 s a test there). The store's side of
a switch is the 45 ms reload above.

### The extension's memory

iOS ends a Notification Service Extension that goes past about 24 MB, silently: the
reader just gets the relay's generic text. The extension now logs its footprint and its
peak (`phys_footprint`, the number jetsam counts) once per notification, under subsystem
`ca.pickysysadmin.Pondping.NotificationService`, category `memory`. Only the numbers are
logged. To read it on a device:

```sh
log stream --predicate 'subsystem == "ca.pickysysadmin.Pondping.NotificationService" AND category == "memory"'
```

On the Mac, or in Console with the device selected.

**Measured on 2026-11-30, on Eric's iPhone, with Xcode attached** (Attach to Process,
Wait for launch), for one message on a subscribed topic:

| Build | Memory gauge |
|---|---|
| Debug | 32.7 MB |
| Release | 29.2 MB low, **49 MB peak** |

Both are over the roughly 24 MB usually quoted for a Notification Service Extension.
Apple doesn't publish the limit, and the debugger adds overhead of its own, so these are
upper bounds rather than the number jetsam sees. They're still far enough over that the
extension's memory has to be measured without a debugger and trimmed before release.
That's **#24**, which #18 now depends on. Its lead approach is Eric's: an inbox file the
extension appends to, moved into the store by the app, so the extension never opens
SwiftData.
The first suspects are opening the whole SwiftData store, and decoding an image
attachment.

**The log line didn't help.** In a log archive from the iPhone (`sudo log collect
--device-name … --last 10m`, over USB), the extension's run is complete, from the
keychain read to "Received replacement content", but none of Pondping's own `Logger`
lines appear.

**Resolved in #24 (`17-extension-memory.md`).** The extension now saves a per-step report
to the App Group, which Settings → About shows and `devicectl` can copy off the phone.
Without a debugger, a Release build peaks at 4–6 MB, whatever the store's size. The
numbers above were the debugger's overhead, and the inbox wasn't needed.

## Open questions for later issues

- **`MacKeyboardTests.testTheWindowComesBackFromTheWindowMenu` is flaky in the full Mac
  suite.** It failed twice inside full runs, at reselecting a topic in the reopened
  window, and then passed five times in a row on its own, with and without #17's
  streaming change. On clean `main` it passed once on its own.

- **A topic shows its newest 500 messages.** `MessageListModel.fetchLimit` bounds every
  load, which is why a 10,000-message topic scrolls and reloads cheaply. Older messages
  are reachable only by search. Paging further back on reaching the end would be a
  feature, not a fix, and isn't in #17's scope. It's #23. *Done in #23: 500 is now the
  page size, and reloads stay on the pages loaded (`23-message-paging.md`).*
- **`LinkTests.testLinkToNewServerAddsItFirst` is also flaky on the Mac**, before it gets
  to its scroll. XCUITest sometimes reports the main window as an "interrupting element"
  over Add Server's sheet, and handling it (re-activating the app) dismisses the sheet, so
  the Add button is gone. It failed that way once in five Mac runs, and once at
  Subscribe in the first full run. The other runs pass, scroll included.
- **`LinkTests.testLinkToNewServerAddsItFirst` now scrolls to its row.** The 44-point
  server header buttons made each header taller, and on an iPhone the third server's
  section starts below the fold, where a lazy list hasn't made the row yet.
- **The iPad's `WindowGroup`** still shares one `MessageListModel` across Stage Manager
  windows (#16's note). That's unchanged here.
