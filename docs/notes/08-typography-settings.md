# Typography and appearance settings (#9)

These decisions were made on 2026-11-27 while adding the text options and building out
the Settings pane.

## What's there

| File | Contents |
|------|----------|
| `Features/Settings/AppSettings.swift` | `AppSettings`, the one owner of every user setting, and `AppTheme` |
| `Features/Settings/TypographyControls.swift` | `TypographyTarget` (list or body), `TypographyControls` (size, family, reset) and `TypographyButton` (the "AA" popover) |
| `Features/Settings/SettingsView.swift` | Servers, Appearance, Message List, Message Text, Reading, Notifications, Storage and About |
| `Features/Settings/AcknowledgementsView.swift` | ntfy-ios and gemoji, both MIT, with the licence text |
| `App/AppVersion.swift` | Version and build from `Info.plist`, copied from Pondscroll |
| `Features/Messages/MessageOrder.swift` | `MessageOrder`, which used to be in `MessagePreferences.swift` |

## Decisions

**One `AppSettings` replaces `SidebarPreferences` and `MessagePreferences`**, as
Pondscroll did. The keys #5 and #8 wrote are unchanged (`sidebar.sort`,
`sidebar.hidesRead`, `messages.order`), so a development install keeps them, and
`AppSettingsTests.earlierKeys` pins them. It's local only. There's no iCloud mirror (#20),
so Pondscroll's `CloudSettingsSyncing`, key lists and `reloadGeneration` didn't come
across.

**The list and the message body have separate size and family settings.** Pondscroll keeps
its list and reader separate for the same reason: a dense list of headlines and a long
message are read at different sizes. The detail builds a `ListTypography` from the body's
pair (`AppSettings.bodyTypography`) rather than getting a type of its own. Its `detail*`
roles were already there, and the detail's header (topic, time, tags) follows the body
too, because it's part of reading the message. #7 left this open.

**Dynamic Type still applies.** Both panes multiply their size by `@ScaledMetric`
(`ListTypography.dynamicTypeScale`). So the 12–28 range is before scaling, and a reader
at an accessibility size gets that on top of their choice. The sidebar and Settings are
chrome and use text styles.

**One "AA" control in three places.** `TypographyControls` is used by the list bar's
button (`messages.bar.typography`, list), by a new button in the detail toolbar
(`detail.typography`, body), and in Settings, where each pair has its own section. Its
identifiers are `type.<list|body>.<smaller|size|larger|family|reset>`.
`presentationCompactAdaptation(.popover)` keeps it a popover on an iPhone, so you can
watch the text change.

**Theme** is one `preferredColorScheme` on the window, on the Mac `Settings` scene, and
on `RootView`'s sheet slot, because a sheet is hosted apart from the window (Pondscroll).
The sheets Settings opens (Add Server, Acknowledgements) repeat it for the same reason.

**"Mark-read behaviour" is a "Mark Read When Opened" toggle, on by default.** The issue
didn't define it. With it off, a message stays unread until the detail's toggle or
mark-all marks it, for people who use Unread as a to-do list. **The last-read marker
still moves on open** (#8), because the marker is a position, not read state. Marking
read on scroll was not chosen: on the Mac, scrolling doesn't report seen rows (#8, #16).

**"Render markdown" is a global toggle, on by default.** Off, a `text/markdown` body
shows as it was sent, still linkified. The list's preview is plain text either way. The
per-topic "always render markdown" switch that #7 deferred still needs a V2 schema and
stays deferred.

**Servers in Settings** lists each server with its topic count and the "No instant push"
label, a Remove button (with the sidebar's confirmation wording), and Add Server…, which
opens `AddServerView` in a sheet over Settings. Topics stay in the sidebar.

**Notifications and Storage are placeholders.** Each is one grey row, with a footer
that says what happens now. No pruning runs yet, so "kept until you delete them" is
accurate until #11.

**Acknowledgements** credits ntfy-ios (Copyright (c) 2022 Copephobia) and gemoji
(Copyright (c) 2019 GitHub, Inc.), the source of the emoji alias table #7 took from
ntfy-ios. Both are MIT, and the licence text ships in the app because an App Store build
is a copy.

**Send Feedback** (#76) sits in About after Built (and Last Push Memory) and before
Support Pondping, as in Pondscroll. `AppContact.feedbackURL()` is a `mailto:` to
`AppContact.email` with "Pondping <version> (<build>) feedback" as the subject and **no
body**, so nothing about the reader's servers or topics leaves the app unless they type
it. The row is a `Link` around `LabeledContent` so the address stays on screen for
anyone with no mail app set up. A SwiftUI `Link` isn't one of the calls
`check-threat-model.sh` matches, and it only opens on a tap, so it carries no
`tap-rule`.

**Website** (#77) is a plain `Link` to `AppContact.website`
(`https://pondping.pickysysadmin.ca/`), after Support Pondping and before
Acknowledgements (Privacy Policy will go between them). Like Send Feedback it needs no
`tap-rule`. The UI test checks the row is there but never taps it, since that would
leave the app for the browser. The page wasn't up when the row landed (the host served
another name's certificate), so #18 carries a reminder to publish it before v1 ships.

**Privacy Policy** (#78) is a plain `Link` to `AppContact.privacyPolicy`
(`https://pondping.pickysysadmin.ca/privacy/`), between Website and Acknowledgements.
App Review guideline 5.1.1 wants the policy reachable inside the app as well as in App
Store Connect. The URL keeps the **trailing slash**: Pondscroll's host 301s `/privacy`
to `/privacy/`, and Pondscroll's App Store listing uses the slashed form. App Store
Connect's privacy policy field (#18) must carry exactly this URL. Like the other links
it needs no `tap-rule`, and the UI test checks the row without tapping it. When it
landed the host answered but `/privacy/` was a 404; #18 owns writing the page.

## Tests

- `AppSettingsTests` covers defaults, a relaunch round trip of every setting, the list
  and body staying independent, clamping on write and on read, each reset leaving the
  other pair alone, unknown stored values, the earlier keys, the theme's colour scheme,
  the server row's detail and `AppVersion`.
- `AppContactTests` covers the feedback `mailto:`: address, versioned subject, no body.
- `SettingsTests` (UI):
  - every section's controls (Website and Privacy Policy included, untapped), Send Feedback showing the
    address, and the
    Acknowledgements sheet
  - the list's popover growing the list title live, and the size surviving a relaunch
    while the body's size stays put
  - the theme and Render Markdown surviving a relaunch
  - Mark Read When Opened off, which leaves the unread count alone
- `UITestSupport` gained Pondscroll's `scrollTo`, `openTypography` and
  `dismissPopover`, plus `flip` and `isOn` for form toggles.
- **Mac UI tests: launches can come up with no window.** The first Mac run failed 13 of
  14 tests at `sidebar.root`, with only the menu bar in the hierarchy: the app had been
  quit with its window closed, and macOS restored that on every launch. `UITest.launch`
  now passes `-ApplePersistenceIgnoreState YES` and, if no window appears within 10
  seconds, presses ⌘N, both as in Pondscroll's `StoreScreenshotTests`. Even with the
  flag, about half of launches needed ⌘N, and #8's code did too, so it isn't something
  #9 caused. After the change: 14 passed, with 3 skipped (the two live-server tests and
  the iPad-only scroll-marker test).

## For later issues

- **#10, #11:** `SettingsView.storageSection` is the slot. Replace the placeholder row and
  its footer. Once #11 prunes, the footer's "kept until you delete them" is no longer true.
  Retention goes on `AppSettings`. (#10 added the attachment rows. See `09-attachments.md`.)
- **#12, #13:** `SettingsView.notificationsSection` is the slot.
- **#16:** check that the detail's "AA" toolbar button and the popovers look right in the
  Mac's unified toolbar. Also check by hand whether a normal launch (not under
  XCUITest) ever opens with no window. If it does, the app needs to open one itself.
- **#17:** VoiceOver reads the size as "Text size 17". Check the steppers with the rotor.
  Check the largest accessibility sizes times a 28-point setting.
