# Settings from their own domain, and button categories (#107)

Written 2026-12-22, from the fourth security audit. All three findings held against the code. Two
of them are the same defect.

## Settings are read only from where they were saved (X-42a8686748)

`UserDefaults` answers from a search list, not from one file. On the Mac another app can put a value
in that list without access to Pondping's container. Measured on macOS 27 with a throwaway tool and
a throwaway key:

| Where the value comes from | Beats a saved value | Answers when nothing is saved |
|---|---|---|
| A launch argument, `-key value` | Yes | Yes |
| The account's global domain, `defaults write -g key value` | No | Yes |

Both reach suites as well as `.standard`. So the App Group suite was open to it too, which holds the
critical-alert opt-ins. The app would have shown an opt-in from an argument, and saved it at the
next change to any topic's setting.

**The audit's first suggestion doesn't work.** After
`removeVolatileDomain(forName: UserDefaults.argumentDomain)`, on `.standard` or on the suite, the
argument was still returned. It wouldn't have covered the global domain either.

**The fix.** `UserDefaultsSettingsStore` reads with `CFPreferencesCopyValue`, which takes the exact
domain, and still writes through `UserDefaults`. Every setting goes through that type, in the app
and in the extension, so this covers them all and not only the relay URL and retention. It sees
another process's writes, and its own at once. (`AlertedMessages` depended on that until #119 moved it
to files.)

- It's made from a suite's name, because a `UserDefaults` can't say which domain it writes. Don't add
  an initialiser that takes one.
- **Don't read a setting straight from `UserDefaults` or `@AppStorage`.**
- Test launches read the same way, so a setting can no longer be passed as a launch argument, in a
  UI test or by hand. The `-PondpingUITest…` flags aren't settings, and still work (N4 in
  `THREAT-MODEL.md`).

## Button categories (F-7e210942ac, F-29b435cc80)

A notification's category is named after a hash of its button labels. The labels were joined with
U+001F, on the ground that nobody can type one into a header. A label published as JSON can hold
one, so `["A<U+001F>B", "C"]` and `["A", "B", "C"]` shared a category. Whichever was registered first
gave both its buttons, and a button opens the action at its position, so "C" opened B's URL.

Each label is now hashed after its length in bytes. Labels aren't stripped of control characters:
the encoding holds for any label, and the text shown is the publisher's.

Categories registered by an earlier build keep their old names. Nothing uses them again, and
`merging` drops them as the cap fills.

## Tests

- `SettingsStoreTests`: launch arguments against a suite, the app's own domain and the App Group's.
  Each first checks that the argument does reach `UserDefaults`, so it can't pass for nothing.
- `NotificationActionsTests.F_7e210942ac_labelBoundaries`: the separator, and labels that imitate the
  lengths that replaced it.

All of them fail with the fixes undone.

`SettingsStoreTests` also ran on a real iPad, for the App Group suite. If the extension couldn't read
it there, no alert would ever be critical.

`NotificationTapTests` fails with no banner on a simulator that has lost its notification permission,
as the usual iPhone 17 one had. It passes on a new one (`xcrun simctl create`), so try that before
looking for a bug. **Erasing the simulator doesn't help: delete it and create a new one with the same
name.** On 2026-12-22 the iPhone 17 still failed after `xcrun simctl erase`: iOS granted the permission
without showing the prompt, and the status stayed "not determined". Its replacement passed, twice (#113).
