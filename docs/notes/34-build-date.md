# The build date in About (#61)

Settings' About section shows a **Built** row under Build, so it's easy to tell whether a
fresh build reached a device. Version (`MARKETING_VERSION`) and Build
(`CURRENT_PROJECT_VERSION`) don't change between development builds. On 2026-12-16 a device
install silently left a November 30 build on the iPhone, and nothing in the app showed it.

## Format

`2026-12-16 19:02`: an ISO 8601 date and a 24-hour clock, in the device's time zone. It's a
fixed format, not a locale-formatted one (Eric's call), so it reads the same on every device.
There are no seconds and no zone name, because the row is for spotting a stale build, not for
timing one. `AppVersion.describeBuilt(info:timeZone:)` formats it and returns `—` when the
stamp is missing, blank or unparseable, like the other About rows.

## How the time is stamped

The app target's last build phase, **Stamp Build Date**, is a Run Script that writes
`BuildStamp.plist` into the bundle's resources folder
(`$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)`) with one key,
`PondpingBuildDate`, set to the UTC time as ISO 8601. `AppVersion.built` reads it from
`Bundle.main`.

- **Not the executable's modification date (the issue's option B).** Nothing promises an
  installer keeps file dates, and Apple re-encrypts an App Store build's binary. A value
  inside the signed bundle survives any install.
- **Not an Info.plist key (option A as written).** Info.plist is the output of another build
  task, and `ENABLE_USER_SCRIPT_SANDBOXING` only lets a script write the outputs it declares.
  Declaring Info.plist as an output would claim another task's file. A file of its own avoids
  both problems.
- **`"run-on-every-build": true` is required.** The Xcode docs say a script with no input
  files runs on every build, but Xcode 27.3 skipped it on an incremental build with nothing
  changed, and kept the old stamp. With the flag, two builds in a row without a clean gave
  `02:09:17Z` and then `02:09:23Z`. In the JSON project format this is the key for the old
  "Based on dependency analysis" checkbox, unchecked.
- The script is inline in the project, not in `scripts/`. Under sandboxing, a script file
  would have to be a declared input.
- The phase runs before code signing. `codesign --verify --strict` passes on the iOS
  Simulator and macOS builds. On macOS the file is in `Contents/Resources/`.
- The phase was added with `xcrun xcodeproj target phase add-script`, Xcode 27's CLI for
  the JSON project. It has no flag for run-on-every-build, so that key was added by hand.

## Tests

- `AppSettingsTests`: a stamp in UTC and at a fixed −8 offset (a fixed offset: this Mac's
  tz data puts `America/Vancouver` at −7 in December), plus nil, empty, blank, unparseable and
  non-string values giving `—`.
- `SettingsTests.testSettingsShowsEverySection` checks that the row shows a date and time,
  which catches the phase not running in a test build. It reads the row's `text`: on the Mac the words are the
  value and the label is empty, so the check read `label` and failed there until #75.
