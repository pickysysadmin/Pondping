# App shell, sidebar and design tokens (#5)

These decisions were made on 2026-11-26 while building the split-view shell.

## What's there

| File | Contents |
|------|----------|
| `Design/Palette.swift`, `Spacing.swift` | Copied from Pondscroll unchanged, apart from comments |
| `Design/Typography.swift` | `AppFontFamily` (without Pondscroll's CSS stacks), the sidebar's `Typography` roles, and `ListTypography` for #7 and #9 |
| `App/RootView.swift` | `.balanced` `NavigationSplitView` with a `NavigationStack` detail column, a nil launch selection, one sheet slot, and the session restore |
| `App/ReadingSession.swift` | `ReadingSession` (scope and read filter), `ReadFilter`, and `ReadingSessionStore` |
| `Features/Subscriptions/SidebarModel.swift` | Server sections, sort, hide-read, empty states. `SidebarSort` and `SidebarEmptyState` |
| `Features/Subscriptions/SidebarPreferences.swift` | Sort and hide-read, persisted. Gone since #9: both are in `AppSettings` (`08-typography-settings.md`) |
| `Features/Subscriptions/SubscriptionSidebarView.swift` | Pane 1, and `TopicIconView` |
| `Features/Messages/MessageListView.swift` | **A stand-in for #7**: scope title, unread count, and the Unread/All filter |
| `Features/Settings/SettingsStoring.swift` | The `SettingsStoring` seam and its `UserDefaults` conformance, from Pondscroll |
| `Features/Settings/SettingsView.swift` | An empty `SettingsView` and `SettingsSheet` |

## Decisions

**Settings is a sheet on iOS and iPadOS, and the `Settings` scene on macOS.** The issue
said "the gear opens a sheet". The architecture doc and Pondscroll both put Settings in its
own scene on the Mac (⌘, and the app menu) and draw no gear there, because a
`.navigation` toolbar item lands beside Pane 2's title in the unified toolbar. The doc
won. The UI tests open Settings with ⌘, on the Mac.

**Sort and hide-read go through `SettingsStoring`, not `@AppStorage`.** The issue asked
for `@AppStorage`. The values end up in the same `UserDefaults`, but `@AppStorage` in a
view can't be pointed anywhere else, so a UI test that flipped the sort would leave it
flipped on the developer's own launches. `AppEnvironment` gives a UI-test run (and the
unit-test host) the scratch suite `ca.pickysysadmin.Pondping.uitests`, which is wiped at
launch unless `-PondpingUITestKeepSettings` is passed. #9 folded `SidebarPreferences`
into a single settings owner, `AppSettings`, as Pondscroll did.

**One section per server.** Pondscroll heads its sidebar with its one FreshRSS host.
Pondping can have several servers, so each server's host heads its own section. The top
block was once the app's name, a server count and the `startupFailure` banner; #39 removed
the name (already in the navigation bar) and the count (the section headers show it) as
clutter, so only the banner is left, and only when there is a failure. Sorting applies
within a section. With hide-read on, a section whose topics are all hidden loses its
header too. #6 adds per-server connection state and the "no instant push" label for
ntfy.sh.

**Sort.** Recent activity is the default, using `SubscriptionSnapshot.newestMessageTime`
(the sync marker's time, which this issue added to the snapshot). So a prune doesn't move a
topic down the list. A topic that has never had a message sorts last. Name sort uses
`localizedStandardCompare`. Ties break on the title and then the id, so rows can't swap
between draws.

**Hide read topics keeps the selected topic**, whatever its count (Pondscroll's rule).
Reading the last message would otherwise pull the row out from under Pane 2.

**Icon.** ntfy has no per-topic icon or emoji. Message `icon` URLs exist, but drawing
one in the sidebar would mean fetching arbitrary URLs, and #10 owns downloads. Each topic
gets a monogram tile (its first letter or digit). Whether a topic can have its own emoji
goes to #6, alongside rename.

**Empty states.** `SidebarEmptyState` has three cases: no servers, no subscriptions, and
everything hidden by hide-read. Nothing is drawn before the first load, so a launch doesn't
flash "No servers".

**Reading session.** The scope is stored as `all` or `subscription:<uuid>` (the store's
id, not the topic). The read filter is stored as its raw value. A restored subscription
that no longer exists is forgotten, and the app falls back to the launch state. Pondscroll
also stores the open article, but Pondping has no detail view yet. There's no `path` on
the detail stack yet either, so Pondscroll's `restoringScope` token isn't needed.

**`columnVisibility = .all`.** Without it, an iPad in portrait launches with the sidebar
hidden.

## UI tests

`PondpingUITests/UITestSupport.swift` has `UITest.launch`, `element(_:in:)`, `select`,
`openSettings`, `closeSettings` and `XCUIElement.tapOrClick()`. Use `tapOrClick()` for
every press, because `tap()` is dropped on macOS 27.

`UITest.showSidebar` goes back only when Pane 2 is on screen. Right after launch the
sidebar isn't hittable yet, and the first navigation-bar button on Pane 1 is the Settings
gear, so "go back whenever the sidebar isn't hittable" opened Settings by accident.
Since #38 it checks for `messages.root` in the tree and presses the bar's `BackButton`,
which Pane 1 doesn't have. It used to wait for `messages.title` to be hittable, but a
list scrolled a little past its top tucks that large title under the navigation bar
(`LastReadTests.testScrollingToTheNewestMovesTheMarker` left it at y = −37.7). The helper
then stayed on Pane 2 and the next `select` timed out looking for a sidebar row.

Type into a field with `UITest.type(_:into:)`, not `tapOrClick()` then `typeText`. It
waits for keyboard focus and taps a second time if the first didn't take. On a freshly
booted simulator the first one doesn't (#38, see `04-gentle-test-runs.md`).

**On macOS, read text with `XCUIElement.text`, not `.label`.** AppKit reports a
`StaticText`'s words as its `value` and leaves the label empty, even with
`.accessibilityLabel` set. UIKit uses `label`. `text` returns whichever is set. A segmented
`Picker` is a `RadioGroup` on the Mac, so use `UITest.filterSegment` and `UITest.isChosen`
(a radio button reports selection as a value of 1). The empty-state row has an explicit
label because `.combine` alone came through empty. The UI suite is green on iPhone, iPad and
Mac.

`ContentUnavailableView` merges its label and description into one accessibility element,
which drops the identifiers inside it. Pane 2's stand-in uses plain `Text`s for that
reason.

The in-memory fixture reseeds with fresh UUIDs on every launch, so a UI test can't restore
a *topic* across launches. `testRelaunchRestoresTheScopeAndFilter` restores Unread and the
All filter. Its third launch checks that a stored topic which no longer exists falls back
to the launch state.

## For later issues

- **#6**: call `environment.sidebar.load()` after a sync and after adding or removing a
  server or subscription. Add the add-server and subscribe cases to `RootView.Sheet`, and
  a button to the `.noServers` and `.noSubscriptions` empty rows. Call
  `readingSession.clear()` (or reset the selection) when the selected subscription is
  deleted. Decide whether to store a per-topic emoji. Label ntfy.sh's section.
- **#7**: replace `MessageListView`'s body and keep its signature (`scope`, `readFilter`).
  If the detail stack gets a `path`, bring back Pondscroll's `restoringScope` token in
  `RootView` and add the open message to `ReadingSession`. Reload the sidebar after read
  state changes.
- **#9**: `ListTypography.defaultFontSize` moves into the settings. Consider folding
  `SidebarPreferences` into a single `AppSettings`. (Done: see `08-typography-settings.md`.)
