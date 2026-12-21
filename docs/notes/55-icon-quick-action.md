# Mark All as Read from the Home Screen icon (#94)

Touch and hold the icon on iPhone or iPad, and the menu has **Mark All as
Read**.

## It opens the app

The issue asked for this "without opening the App". iOS doesn't offer that: a
Home Screen quick action always "launches or resumes your app"
(`UIApplicationShortcutItem`), and the iOS 27 SDK has no background form. The
alternative was an App Shortcut (App Intents), which does run in the
background, from Spotlight, Siri, the Shortcuts app or the Action button, but
can't appear in the icon's menu. Eric chose the menu item only (2026-12-21).

## What it does

- **The same as Unread's own Mark All as Read** (#62): every topic, muted ones
  included, up to each topic's newest stored message (#83), with no
  confirmation. It goes through `AllReadMarker` like every other mark.
- **`AppEnvironment.markEverythingRead()`** waits for `prepareStore()`, marks,
  then asks for the badge and read sync itself. `RootView` normally does that
  when `totalUnread` changes, but on a cold launch it may never see it change.
- **The app opens where it was.** The action doesn't choose a screen.

## How it's wired

- **Declared in `Pondping-Info.plist`**, not set at run time, so it's there
  before the first launch. It's always shown, even with nothing unread.
- **`SceneDelegate`** (`App/QuickAction.swift`). SwiftUI has no modifier for
  quick actions, and the app delegate's callback is deprecated since iOS 26.
  `AppDelegate` names the class in the scene's configuration, and SwiftUI
  still runs the window. `ntfy://` links and notification taps still work.
- **Two ways in.** An action that launches the app is in `willConnectTo`'s
  options, and `performActionFor` isn't called for it.
- **No queue**, unlike `NotificationRouter`: `PondpingApp.init` sets
  `QuickAction.perform` before UIKit connects a scene.

## Tests

- `PondpingTests/QuickActionTests.swift`: the plist's types match
  `QuickAction`, and the mark works before anything has loaded.
- `PondpingUITests/QuickActionTests.swift`: the real icon menu, with the app in
  the background.
- **The cold launch, by hand** (2026-12-21, iPhone 17 simulator, iOS 27.0). The
  system launches the app without a test's arguments, so there's no fixture. A
  build of the previous commit ran first with three unread messages in the real
  store, then this one was installed over it, in case iOS kept the old
  scene configuration. The icon's action marked all three read, and a second
  cold launch ran it again.
- To repeat that, install the new build with `simctl install`. `xcodebuild
  test` left the old one in place, because the test never launched the app.
