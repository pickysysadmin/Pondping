# The Mac UI suite as a whole (#36)

Found on 2026-12-04 in #21 and fixed on 2026-12-13. Run whole, the Mac UI suite failed 3 to
5 tests a run, a different set each time. Each one passed when run on its own.

## The cause: `XCUIApplication.open(_:)` starts a second app

On the Mac, `app.open(url)` doesn't hand the link to the running app. It starts **a second
instance** of the same binary, with the same launch arguments, about 2 s after the first.
A process log during `LinkTests` showed two Pondping processes per test. XCUITest
terminates only the instance it launched, so the second one outlived its test. In one full
run a single stray (from `testLinkToNewServerAddsItFirst`) ran for 8 minutes, to the end of
the suite.

The stray took the front whenever a test's app was terminated, and sometimes kept it while
the next test's app launched. That app then came up in the background
(`state == .runningBackground`, and `activate()` couldn't move it within 10 s). XCUITest
hit-tested a control and found only the app's own window there, treated it as an
"interrupting element" for about 6 s, then activated the app, which ate the click. The
errors were:

- "Application … is not foreground and does not allow background interaction"
- "no matches found" for a control that should be on screen, because the click before it
  went to activating the app instead
- "Root elements for target and hit elements should be equal"

That fits every observation in the issue:

- **Order.** Every failure, in #36's runs and in this session's, came at or after
  `LinkTests` in alphabetical order. Tests before it never failed.
- **Moving targets.** Whether the stray wins the front during a launch is a race, so the
  failing tests change from run to run.
- **Passing alone.** `ONLY=` runs one test, with no `LinkTests` before it.
- **The 2026-11-29 pass.** #16's whole-suite Mac run (27 passed, 2 skipped) was committed at
  16:26 that day. `LinkTests` arrived with #14 at 18:56, so no whole Mac run had included it
  until #21's.

Logging the frontmost app every half second (`lsappinfo front`) found it: during the run,
the front kept going back to one Pondping pid that wasn't the test's.

### The fix

`UITest.open(_:in:)` replaces `app.open(url)` in `LinkTests`. On the Mac it finds the one
running Pondping with `NSRunningApplication`, opens the link with
`NSWorkspace.open(_:withApplicationAt:configuration:)` aimed at that instance's own bundle
(which reuses the instance), and asserts that there's still exactly one Pondping running.
On iOS it still calls `app.open(url)`.

Aiming at the running instance's bundle matters on this machine. Launch Services knows
about a dozen copies with Pondping's bundle ID: Debug and Release builds in three
DerivedData folders, plus builds left in old sessions' scratchpads. A plain
`NSWorkspace.open(url)` could pick any of them.

## A second bug: the Window menu had no way back to the window

`testTheWindowComesBackFromTheWindowMenu` (and the launch helper's fallback) clicked
`app.menuBars.menuItems["Pondping"].firstMatch`, and that matched ** ▸ Recent Items ▸
Pondping**: the log shows XCUITest opening the Apple menu and hovering Recent Items, and
the item's identifier is `_recentItemRequested:`. Picking a Recent Item relaunches the
running app, which brings its window back, so the test passed without the Window menu ever
working.

Scoped to the Window menu, the query found nothing. **SwiftUI doesn't list the `Window`
scene in the Window menu on macOS 27**, with the window open or closed. Eric confirmed it
in his own copy on 2026-12-13, so it wasn't something the tests caused. #16's "the Window
menu brings it back" had stopped being true at some point, and the test hid it.

The fix is in the app. `PondpingCommands` adds a **Pondping** item (⌘0, as in Mail's
Message Viewer and Messages) before the Window menu's arrangement items, calling
`MainWindow.show()` like the menu bar extra does. Since SwiftUI lists nothing, there's no
duplicate when the window is open. `UITest.openWindowFromWindowMenu(in:)` clicks it
through the Window menu, so the test checks the menu again.

## A guard kept: `UITest.bringToFront`

After a launch or a link, the Mac waits for `.runningForeground` and activates the app if
needed, logging `[Pondping UI test] app in the background (state …); activating`. With the
stray gone it shouldn't fire. If that line shows up in a run, something else is taking the
front: look for a second Pondping first.

## The contrast failure

`testAddServerAndSubscribePassTheAudit`'s contrast failure in the Instant Push setup sheet
was fixed in #22, which added the push check's footer (6.4:1) to the Mac's checked
contrast elements (`16-accessibility-and-performance.md`). It passed in every run here.

## False leads, for the record

- **The `MenuBarExtra` scene** (#21). See `21-mac-login-and-menu-bar.md`.
- **A macOS or Xcode update, or another app taking focus.** The only apps that took the
  front during a run were Pondping and iTerm2. iTerm2 took it between tests, which is
  harmless.
- **Cooperative activation in `launch()`.** `launch()` leaves the app in front. The
  background launches all came from the stray instance.

## Checking it

A long Mac run that fails with focus errors: log the Pondping processes during the run.

```sh
while true; do ps -axo pid=,command= | grep '[P]ondping.app/Contents/MacOS/Pondping'; sleep 1; done
```

More than one at a time, outside the second or so a relaunch takes, is the bug coming back.

## Checked on 2026-12-13

With Eric at the machine and nothing else running, on macOS 27.2.1 and Xcode 27.2:

- Before the fix: 3 and 4 failures in two full Mac runs, all at or after `LinkTests`.
- After both fixes: two full Mac runs in a row, 39 passed, 0 failed, 6 skipped each, with
  no `app in the background` line in either log.
- Unit tests on iPhone (435) and Mac (438), and `LinkTests` on iPhone (4), all pass.

## Five failures on macOS 27.3 (#75)

#64's full Mac run on 2026-12-19 (macOS 27.3, Xcode 27.3) failed five tests. None was an
app bug.

- **`AttachmentTests` (three tests): macOS 27.3.** The attachment status is an `HStack`
  of a progress view and a `Text`, combined with `.accessibilityElement(children:
  .combine)`. On 27.2.1 the combined element carried the words in `label`. On 27.3 they're
  in `value` and the label is empty, and the tests read `label`. Bisected by running
  `AttachmentTests` on 27.3 at `6589fad`, the commit whose full run was green on
  2026-12-13: the same three failed, so the code hadn't changed, the OS had.
- **`SettingsTests.testSettingsShowsEverySection`: since #61.** The Built row is a plain
  `Text`, and AppKit reports a `StaticText`'s words as its value (#5). #61 read
  `label`, so the check has failed on the Mac since it was added. #61 ran UI tests on the
  iPhone only.
- **`AccessibilityTests.testMainScreensPassTheAudit`: the Settings window on top.** The
  audit reads contrast off a screenshot. Settings is its own window on the Mac, and with the
  main window where it was that day, Settings' title bar sat over the Backups sidebar row,
  so the row's frame was measured against Settings' pixels (the audit's screenshot shows it
  covered). The same row, uncovered on the message-list screen of the same run, only
  "nearly passed". Whether it's covered depends on where the windows are, which is why
  it showed up now.

**Fixes, all in the tests.** The status and Built checks read `XCUIElement.text`
(label, else value), the helper made for this in #5. **Use `text`, never `label`, to read
what a view says in a test that runs on the Mac.** The audit exempts an element that has
an identifier, lies inside the Settings window's frame and isn't in that window ("behind
the Settings window"), the Mac's counterpart to the iOS "behind the sheet". Settings'
own text is still checked.

Checked on 2026-12-19, with Eric at the machine: full Mac UI suite 49 passed, 0 failed,
7 skipped; the new exemption fired once, on that row; unit tests on iPhone (637) and Mac
(640), and `AttachmentTests` and `SettingsTests` on iPhone (7), pass.
