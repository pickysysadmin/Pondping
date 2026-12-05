# Open at login and the menu bar extra (#21)

These decisions were made on 2026-12-04. Both came from #16's backlog (`14-macos.md`).

## What's there

| File | Contents |
|------|----------|
| `App/LoginItem.swift` | `LoginItem`: Settings' Open at Login toggle over `SMAppService.mainApp`, and `isLoginLaunch`, which reads the launch Apple Event |
| `App/AppDelegate.swift` | `applicationDidFinishLaunching`: a login launch hides, and every launch starts the services |
| `App/AppEnvironment.swift` | `prepareStore()` and `startServices()`, the launch work that used to be in `RootView`. `refreshMenuBar()`. `LaunchLog` |
| `App/PondpingApp.swift` | Hands `startServices` to the delegate. Adds the menu bar extra scene. `MainWindow.show()` unhides and activates |
| `Features/MenuBar/MenuBarModel.swift` | The count and the newest unread messages |
| `Features/MenuBar/PondpingMenuBarExtra.swift` | The `MenuBarExtra` scene, its label and its menu |
| `Features/Settings/SettingsView.swift` | The Mac section: Open at Login, Show in Menu Bar |

## Decisions

**Both are off by default.** The reader turns them on in Settings ▸ Mac. App Review rules
out opening at login without consent (guideline 2.4.5), and a menu bar icon nobody asked for
is clutter.

**`SMAppService.mainApp` is the source of truth for Open at Login.** The reader can also
remove Pondping in System Settings ▸ General ▸ Login Items, so nothing is stored in
`UserDefaults`. Settings reads the status each time it opens. If the status is
`.requiresApproval` (switched off in System Settings), the toggle stays on, the footer
says so, and an "Allow in Login Items…" button opens that pane. Only the reader can
allow it there.

**A login launch comes up hidden, with no window.** It's told apart by the
open-application Apple Event's `keyAEPropData`, which is `keyAELaunchedAsLogInItem`. That's
the only signal: `mainApp` launches the app itself, with no arguments of ours. A launch
agent could pass an argument, but it would show in Login Items as a background item, not
as Pondping. The event is only current in `applicationDidFinishLaunching`, which is too late
for `.defaultLaunchBehavior` to suppress the window. But `NSApp.hide` there turned out to
stop SwiftUI from making the window at all, so nothing flashes on screen. Unhiding doesn't
make it either. A reopen does: a Dock click, `open`, the menu bar extra, or a notification.

**The launch work moved out of `RootView` (the important part).** With no window,
`RootView.task` never ran, so a login launch had no prune, no Mac schedulers (#11, #13),
no attachment sweep and no push registration. Those were the reason to open at login.
`AppEnvironment.prepareStore()` (the UI-test fixture, then the sidebar) and
`startServices()` (the prune, schedulers, attachments and push) each run once per process
and share their task with every caller. The Mac's `AppDelegate` starts them at every
launch, through a closure `PondpingApp.init` hands it. `RootView` awaits them on every
platform. The order in `RootView` is unchanged: the store, then links, opens and the
restore, then the welcome, then the services, then the live stream. One side effect: a Mac
window reopened after ⌘W no longer runs the prune, the scheduler start and push a second
time.

**A hidden launch has no live stream.** Like a closed window since #16, it relies on push
and the background refresh. The stream starts when the window opens and the app becomes
active.

**The menu bar extra is a `.menu`, with its own small model.** It's a way into the one
window, not a second reader. `MessageListModel` is Pane 2's, with its scope, search and
filter, and reading it from the menu would show or move whatever the window has. `#16`
kept the Mac to one window for the same reason. `MenuBarModel` loads the count and the ten
newest unread messages. Choosing one calls `AppEnvironment.open(subscription:messageID:)`,
the notification tap's route, so the window opens on it and it's read as usual.

**Muted topics are left out of the count and the list,** the Dock badge's rule. With a muted
topic, the model queries each unmuted topic, so a muted topic's flood can't push the rest
off the menu.

**Reloads.** The model reloads with the panes after sync, attachment, prune and subscription
writes (`CoalescedReload`), after the extension's writes, when the sidebar's total changes
(reading in the window), and when the setting turns on. Only while it's shown.

**Headlines are cut at about 60 characters,** at a word. A menu is as wide as its longest
item.

**`MainWindow.show()` unhides and activates before opening.** The menu bar extra doesn't
activate the app the way a notification click does. A click synthesized through System
Events opened the window but left another app in front, which looks like cooperative
activation refusing a request that isn't backed by a real click. Eric needs to check a real
click by hand (below).

## Checked

- `MenuBarTests` (unit): newest first, the limit, muted topics, shortening, the login
  item's status and failures, and which Apple Events count as a login launch.
- By hand, with a launcher that opens the app through `NSWorkspace.OpenConfiguration` with a
  fake login Apple Event (and `-PondpingUITesting`, so in memory and offline). A login
  launch is hidden with no window, and logs `launch: login item, hidden` then
  `launch: services start`. A plain launch shows the window. `open` on the hidden app
  brings the window. With the fixture, the menu bar shows the bell and 32. The menu lists
  the newest ten with their topics. Choosing one with the window closed reopens it on that
  topic, and the count drops to 31. From a hidden login launch, Open Pondping makes the
  window.
- To pass a boolean setting as a launch argument, use `-key '<true/>'`. `-key YES` arrives
  as a string, and `UserDefaultsSettingsStore.bool` reads `as? Bool`.
- `log` is a zsh builtin. Use `/usr/bin/log show --predicate 'category == "launch"'`.

## Still to check on a real login (Eric)

1. Settings ▸ Mac ▸ Open at Login on. Pondping appears in System Settings ▸ General ▸ Login
   Items.
2. Log out and back in. Pondping should be running (Dock dot) with no window, and
   `/usr/bin/log show --last 10m --predicate 'subsystem == "ca.pickysysadmin.Pondping" AND category == "launch"'`
   should show `login item, hidden`. If it shows only `services start`, the real login event
   lacks `keyAELaunchedAsLogInItem` and the window will have opened. That's harmless, but
   note it here.
3. With Show in Menu Bar on, a real click on a message in the menu brings Pondping to
   the front.
4. "Reopen windows when logging back in" may relaunch Pondping as a login item too, and so
   hidden. That's acceptable if so.
