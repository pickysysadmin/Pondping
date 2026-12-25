# App Store and website screenshots

Written 2026-12-25 (#142). `scripts/store-screenshots.sh` takes them, and they're committed
in `docs/appstore/screenshots/<device>/<light|dark>/`.

| Device | Size | Shots |
|---|---|---|
| iPhone 18 Pro Max | 1320×2868 | `01-topics`, `02-unread`, `03-message`, `04-attachment`, `05-text-size`, `06-settings`, `07-add-server` |
| iPad Pro 13-inch, landscape | 2752×2064 | The same, with `01-topics-and-unread` in place of 01 and 02 |
| Mac | 2880×1800 | As the iPad's. Each is a window on a plain background |

The script and `StoreScreenshotTests` are adapted from Pondscroll's. What differs:

- **Made-up messages, not a live account.** `StoreScreenshotFixture` seeds them in memory,
  behind `-PondpingUITestStoreScreenshots`. A run needs no server or credentials, looks the
  same every time, and doesn't touch the Mac app's own data. It's apart from `UITestFixture`,
  whose messages are awkward on purpose and whose counts the tests rely on.
- **Light and dark on every device**, chosen through App Theme in Settings, because a Mac
  has no per-test appearance.
- **Dated back from 9:41**, the time in the status bar. Run it after 9:41, or the messages
  are dated from the time of the run.
- **Nothing is redacted.** #142 asked for the username to be, but it's made up like the rest,
  so Eric dropped that (2026-12-25). Hosts are `example.com` and `example.org`.

## Things to know

- **The Mac run needs Eric at the machine**, like every Mac UI test.
- The password field looks empty on iOS. The system leaves a secure field out of
  screenshots.
- In `05-text-size`, the Mac's popover is its own window, so the shot is cut out of the whole
  screen (`windowShot`).
- `SHRINK=0 SHOTS_DIR=<folder>` makes a trial run: it skips the PNG compression, the slowest
  part, and leaves the committed set alone.
- `StoreScreenshotTests` skips in an ordinary suite run.
