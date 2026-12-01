# The Mac's Notification Service Extension never started (#27)

Written 2026-12-01, on macOS 27.2 (Xcode 27.2, 27B52).

## Summary

**On the Mac, the extension had never handled a single push.** Over 7 days, usernoted
received 51 Pondping pushes and killed the extension for "sluggish startup" after every
one of them. About six looked like they got through, but they were a burst whose kill lines
were logged out of order. Every notification showed the relay's generic text, without
Mark as Read or view actions, and the message wasn't stored until the app synced.

**The cause was a missing `Subsystems` key, not slow code.** The fix is one Info.plist key,
on the Mac only:

```xml
<key>NSExtension</key>
<dict>
	…
	<key>Subsystems</key>
	<array>
		<string>NSExtensionService_Subsystem</string>
	</array>
</dict>
```

After the fix, the first probe went from push to rewritten content in 0.3 s, and the
process peaked at 4.6 MB.

## What was happening

- **The extension sat idle, not busy.** A `sample` of the process during a push showed
  the main thread waiting in `xpc_main`'s run loop for the whole window. No Pondping code
  was on any stack, not even `NotificationService.init`. The extension's own log
  subsystem never logged from the extension process.
- **The host waited on a connection nothing answered.** usernoted completes the PlugInKit
  handshake (`Prepare`, then `Begin using`, then `plugin loaded and ready for host`). It
  then connects to `ca.pickysysadmin.Pondping.NotificationService.apple-extension-service`
  to set up the `NSExtension` context. That connection never shows up in the extension.
  Two seconds later the host logs `Unable to setup extension context – Couldn't
  communicate with a helper application` and kills the process.
- **Why nothing answered:** macOS's definition of the extension point, in
  `UserNotifications.framework/Resources/Info.plist` under `NSExtensionSDK` →
  `com.apple.usernotifications.service`, declares the `apple-extension-service`
  sub-service (`XPCService._AdditionalSubServices`) but no `Subsystems`. With no
  subsystem declared, PlugInKit tries `UIKit_PKSubsystem`. That refuses setup on the Mac,
  as the extension logs: `Bootstrapping; external subsystem UIKit_PKSubsystem refused
  setup`. So nothing serves the context. Declaring `NSExtensionService_Subsystem`
  (Foundation's class, which other Foundation-only extension points declare, such as
  AppStoreDaemon's) makes PlugInKit set up the subsystem that does serve it. After the
  fix the log shows `external subsystem [NSExtensionService_Subsystem] initializing`,
  and the host goes straight on to `Extension session created successfully`.
- **iOS is unaffected.** There, the UIKit subsystem sets up the context, which is why the
  same code worked on an iPhone (#12, #24).

Other projects hit the same wall and shipped the same key, for example
trentmcnitt/opentask#458 and aglyn/aglyn#2801. Search for "sluggish startup"
`NSExtensionService_Subsystem`.

## Decisions

- **The key is on the Mac only.** `PondpingNotificationService-Info-macOS.plist` is the
  iOS plist plus `Subsystems`, selected with `INFOPLIST_FILE[sdk=macosx*]`. iOS works
  and was checked on a device, so it doesn't get a change it doesn't need. If the
  extension's Info.plist changes, change both files.
- **There's no test.** XCTest can't stand in for usernoted. The check is the log, below.

## Things that turned out not to matter

- **Several copies of the app on disk.** LaunchServices had four Mac copies of
  Pondping.app registered and PlugInKit knew three copies of the extension, including a
  build left in an old session's scratchpad. Unregistering all but one didn't change the
  kill. usernoted picks the **app** by bundle ID, from the most recently launched copy,
  and then looks for the extension inside that copy. If the extension there isn't
  registered, the log says `Failed to find extension inside …` and you get the generic
  push, which is a different failure. **When testing on the Mac, launch the build you
  mean to test once** before sending a push.
- Entitlements, provisioning profiles (both authorise `group.ca.pickysysadmin.Pondping`),
  the sandbox, `NSExtensionMain`, the principal class name and memory were all fine.

## Checking it on the Mac

Send a message to a subscribed topic, then:

```sh
log show --style compact --info --last 2m --predicate \
  '(process == "usernoted" AND category == "serviceExt") OR process == "PondpingNotificationService"' \
  | grep -e serviceExt -e subsystems -e memory
```

A working push shows `Extension session created successfully`, then `Did receive
notification request`, then `Content was changed`, plus a `Footprint` line from #24's
probe. A broken one shows `Extension will be killed due to sluggish startup` about 2 s
after `Received push`.

**Tooling gotcha:** in Claude Code sessions, `log show` run through the Bash tool returned
nothing, while the same command through `ctx_execute` returned the lines. If the log looks
empty, check through the other tool before concluding that nothing happened.
