# macOS polish (#16)

These decisions were made on 2026-11-29, with Eric at the machine for the Mac UI runs.

## What's there

| File | Contents |
|------|----------|
| `App/AppCommands.swift` | The focused actions (`WindowActions`, `MessageListActions`, `MessageActions`, `TopicActions`) and `PondpingCommands`, the menu bar |
| `App/PondpingApp.swift` | One `Window` scene on the Mac, presented at every launch, with the commands. `MainWindow` brings it back from outside a view |
| `App/AppDelegate.swift` | Closing the window doesn't quit |
| `App/RootView.swift` | Publishes `WindowActions`. j, k and the arrows go between messages. Pane 2's minimum width. The badge follows read-state changes |
| `Features/Messages/RowFrameTracker.swift` | Which rows are on screen on the Mac, from their frames |
| `Features/Messages/MessageListView.swift` | Publishes `MessageListActions`. Space pages. The Mac's seen tracking (`RowVisibilityTracking`, `ScrollSettleTracking`, `ScrollSample`) |
| `Features/Messages/MessageDetailView.swift` | Publishes `MessageActions`. Space pages the body. Takes keyboard focus when it opens |
| `Features/Subscriptions/SubscriptionSidebarView.swift` | Publishes `TopicActions`, its context menu for the Topic menu |

## The menu bar

| Menu | Item | Shortcut |
|------|------|----------|
| File | Subscribe to Topic… | ⌘N |
| File | Add Server… | ⇧⌘N |
| Edit | Find… (Pane 2's search field) | ⌘F |
| View | Refresh | ⌘R |
| View | Hide Read Messages (Pane 2's Unread/All) | ⇧⌘H |
| Go | Back | ⌘[ |
| Go | Next Message, Previous Message | ⌥⌘↓, ⌥⌘↑ |
| Message | Mark as Read / Mark as Unread | ⇧⌘U |
| Message | Mark All as Read… | ⌘K |
| Message | Copy Message | ⇧⌘C |
| Message | Open Link | ⌘O |
| Message | Delete (#42) | none |
| Topic | Mark All as Read (#62), Rename…, Delete Messages After ▸, Mute or Unmute (#40), Critical Alerts, Unsubscribe…, Remove *server*… | none |
| Window | Pondping (#36) | ⌘0 |
| Pondping | Settings… | ⌘, (the `Settings` scene) |

In the window, without a modifier: **j** and **↓** open the next message, **k** and **↑** the
previous one, and **Space** and **⇧Space** page Pane 2's list or the open message.

## Decisions

**Actions are published as focused scene values, as closures.** Each view keeps its own
state (the one sheet slot and `path` in `RootView`, the confirmation dialogs in the
sidebar and the list), and the menu only asks. A nil closure is a disabled item. Scene
values rather than plain focused values, so the menu works whatever has focus inside the
window, and goes grey while Settings is the key window. Mark All and Find close the
detail first, because their dialog and field are drawn on the list.

**No single-key shortcuts in the menu.** A menu item's key equivalent fires before the
focused text field sees the key, so a `j` in the Go menu would stop the search field
taking a "j". j, k and Space are `onKeyPress` handlers on the views instead, which a text
field gets first. For the same reason there's no ⌘⌫ for Unsubscribe: it would beat the
search field's "delete to the start of the line".

**The arrows.** The sidebar's table takes ↑ and ↓ itself and moves between topics, so
they only reach `RootView`'s handler from Pane 2 and the detail. j and k work from
anywhere in the window.

**Next and Previous** (`MessageListModel.adjacentMessage`) go from the open message, or
else from the sticky one just closed. With neither, Next opens the top row on screen and
Previous the bottom one, so the keyboard starts where the eye is. They replace the open
message rather than pushing, so Back returns to the list. Under the Unread filter, a
message read and passed drops out of the list, so k can't go back to it: Hide Read
Messages (⇧⌘H) off keeps them. j, which is most of reading, works the same either way.

**Space pages.** The list scrolls its bottom row on screen to the top (⇧Space: its top
row to the bottom), because a `List` can only scroll to an id. The detail scrolls nine
tenths of its height through a `ScrollPosition`. A page counts as the reader's scroll,
so it moves the last-read marker like any other.

**One window, not a `WindowGroup`.** Every window would share the one
`MessageListModel` in `AppEnvironment`, so choosing a topic in a second window would
move the first one's list. Per-window models aren't cheap: the model is reloaded from
`AppEnvironment` after every sync write. So the Mac has one `Window` scene. It's listed in
the Window menu (as Pondping's own ⌘0 item since #36, because SwiftUI stopped listing it)
and reopened from the Dock, and ⌘N goes to Subscribe. The iPad keeps its
`WindowGroup`, which has the same shared-model problem under Stage Manager. That isn't
new, and it's noted for #17.

**Closing the window doesn't quit.** `applicationShouldTerminateAfterLastWindowClosed`
returns false. The hourly prune (#11) and background refresh (#13) run on
`NSBackgroundActivityScheduler`, which needs the process. A notification clicked while
the window is closed sets `openRequest`, which only a window can act on, so
`AppEnvironment.open` calls `MainWindow.show()`. That uses the `openWindow` captured from
the menu bar's environment, the one SwiftUI value that lives as long as the app.

**`.defaultLaunchBehavior(.presented)`.** The window comes up at every launch, including
after quitting with it closed (checked by hand with System Events: close, quit, relaunch,
one window).

**The "no window at launch" mystery from #9 was the test's launch arguments.**
Arguments become user defaults in `-key value` pairs, and Pondping's own flags have no
value. With an odd number of them, `-ApplePersistenceIgnoreState` was read as the last
flag's value, and the `YES` left over on its own was taken as a document to open, which
a Mac app opens instead of its window. It happened on every launch with
`-PondpingUITestFixtureLastRead`, and on none without it. `UITest.launch` now puts
`-ApplePersistenceIgnoreState YES` first. Any other flag added to a Mac launch must go
after it, or come with a value.

**Seen tracking on the Mac** is by frame and offset. See `07-last-read.md`.
`testScrollingToTheNewestMovesTheMarker` now runs on the Mac. The probe that found it
was a `Logger` read back with `log show`, which worked here, unlike in #8.

**Minimum widths.** The sidebar keeps 220 points. Pane 2 has 380
(`Metrics.messageColumnMinWidth`), where the bottom bar's controls and a two-line headline
still fit.

**The badge follows reading.** Sync writes and the extension's pushes updated the Dock
and Home Screen badge, but reading a message or marking all as read didn't, so the badge
kept the old number until the next message arrived. `RootView` now refreshes it when
the sidebar's total changes. It still needs push turned on, as before.

**Banners, not alerts.** Pondping sets no `NSUserNotificationAlertStyle`, so macOS shows
its notifications as banners, which leave by themselves. Alerts stay on screen until
dismissed, which is the stream of toasts principle 2 rules out. A reader who wants them
picks Alerts in System Settings ▸ Notifications ▸ Pondping. Critical alerts are
unchanged (#15).

**Open at login and a menu bar extra were in the backlog** (eric/Pondping#21, done
2026-12-04; see `21-mac-login-and-menu-bar.md`). Opening at
login is a few lines of `SMAppService`, but the app would open its window at every login.
Telling a login launch apart needs the launch Apple Event, and a menu bar extra is a
second way into a one-window app. Neither is trivial, and push doesn't need the app
running.

## Tests

- `MacKeyboardSupportTests` (unit): Next and Previous from an anchor, at the ends, from
  the screen, and with a missing anchor. Which frames count as on screen. Which offset
  changes are the reader's.
- `MacKeyboardTests` (UI, Mac only): j, k, ↓, ⌥⌘↑, ⇧⌘U and ⌘[ between messages, with the
  sidebar's unread count as the witness. Space and ⇧Space page the divider away and
  back. ⌘F, ⌘K, Topic ▸ Rename… and ⌘N reach their actions. ⌘W closes the window without
  quitting, and the Window menu brings it back working.
- The whole Mac UI suite passed on 2026-11-29 (27 passed, 2 skipped).
- Checked by hand by Eric on 2026-11-29, with real data: a trackpad scroll moves the
  marker. The sidebar's and the Topic menu's Delete Messages After, and Settings'
  Retention pickers, work. A notification click, and its Mark as Read button, open the
  message with the window closed (⌘W) and with the app quit (⌘Q). With the window
  closed, `ca.pickysysadmin.Pondping.refresh` ran on its own after about five minutes
  (`log stream --predicate 'subsystem == "com.apple.xpc.activity"'`). The hourly prune
  hadn't fired yet in that time. It uses the same scheduler.
- `UITest.goBack` still uses the toolbar's Back button, so the other tests don't depend on
  ⌘[.

## For later issues

- **#22** made the message list readable with VoiceOver: on the Mac a row is a button,
  not a selectable link, and the list has no selection, so the arrow keys no longer open
  messages. Next and Previous Message are the keyboard's way through
  (`16-accessibility-and-performance.md`).
- **#17:** VoiceOver and Full Keyboard Access on the Mac menus, and the iPad's menus with
  a hardware keyboard, which no test drives. The iPad's `WindowGroup` shares one
  `MessageListModel` across Stage Manager windows. #16's UI tests cost about 20 seconds each
  on the Mac.
