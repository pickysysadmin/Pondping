# Pondping

An [ntfy](https://ntfy.sh) client for iPhone, iPad and Mac, built for self-hosted ntfy
servers.

## Principles

1. **Privacy first.** There are no analytics, no third-party SDKs and no iCloud sync.
   Data stays on the device. The push relay is content-blind: it never receives message
   content. If a change would send anything new off the device, stop and ask.
2. **Notifications are read like an RSS feed.** There are unread views, a last-read
   marker and comfortable typography. Something you consume like news articles, not a
   stream of toasts.

## Where things are

- **Roadmap:** the tracking issue eric/Pondping#20 lists every issue in order, with the
  **Decisions** every session follows. Work one issue per session.
- **Architecture:** `docs/notes/00-architecture.md`. Read it before starting. The
  `docs/README.md` index lists the other notes.
- **Reference app:** Pondscroll (`~/Documents/Gitrepos/Pondscroll`) is the model for
  layout, design tokens, settings and test scripts. Before writing anything Pondscroll
  already has, read its version and copy and adapt it.
- **Push relay:** a separate repo, eric/Pondping-Relay (Cloudflare Worker + D1).
- **Issues** are on Forgejo at `git.pickysysadmin.ca`, not GitHub, so `gh` doesn't work
  here. Read them through the API with the read-only token in `$FORGEJO_RO_CLAUDE_TOKEN`:
  `curl -H "Authorization: token $FORGEJO_RO_CLAUDE_TOKEN" https://git.pickysysadmin.ca/api/v1/repos/eric/Pondping/issues/<n>`.
  The token can't close issues or tick checklists, so ask Eric to do that.

## Stack

- Swift 6 with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and approachable concurrency.
  SwiftUI and SwiftData.
- iOS, iPadOS and **native macOS**, all with a minimum of 27. One multiplatform app
  target.
- **No SPM dependencies.**
- `Pondping.xcodeproj/project.xcproj` is Xcode 27's JSON project format, and it's safe
  to edit by hand. `Pondping/`, `PondpingTests/` and `PondpingUITests/` are
  file-system synchronized groups, so new files join their target automatically.
  - Every non-source file in a synchronized folder is copied into the bundle. Never put
    `.gitkeep`, README or notes files under `Pondping/`: put documents in `docs/`.
- Bundle ID `ca.pickysysadmin.Pondping`, team `8WB2PKB5YF`, App Group
  `group.ca.pickysysadmin.Pondping`, Keychain group
  `$(AppIdentifierPrefix)ca.pickysysadmin.Pondping` (see `Pondping.entitlements`).

## Building and testing

```sh
xcodebuild build -scheme Pondping -destination 'generic/platform=iOS Simulator'
xcodebuild build -scheme Pondping -destination 'platform=macOS'

scripts/run-tests.sh unit        # unit tests, iPhone simulator
scripts/run-tests.sh unit mac    # unit tests, macOS
scripts/run-tests.sh             # UI tests, iPhone
scripts/run-tests.sh ui both     # UI tests, iPhone then iPad
scripts/run-tests.sh all both    # everything, before a release
```

- Builds must have **zero warnings**. The `appintentsmetadataprocessor` "Metadata
  extraction skipped" line is a tool log, not a build warning.
- Read results from the summary the script prints, which comes from the `.xcresult`
  bundle in `TestResults/`, not from scrolling xcodebuild output.
- Never pass `-parallel-testing-enabled YES`. It overrides the test plan, which keeps
  `PondpingTests` serial.
- Unit tests use Swift Testing (`@Suite`, `@Test`, `#expect`). UI tests are XCUITest
  classes marked `nonisolated`, with `@MainActor` on each test.

## Code style

- Write `///` doc comments that explain **why**, not what: the constraint, the bug it
  prevents, the alternative that didn't work. Reference the issue number, for example
  `(#8)`.
- Follow Pondscroll's idioms. Views read from protocols and stores, not straight from a
  `ModelContext`. Use `#if os(macOS)` only where the platforms really differ.
- Logic borrowed from ntfy-ios (MIT) needs attribution in Acknowledgements.

## Session workflow

1. Read this file, `docs/`, and the **Decisions** in #20.
2. Check that the issue's **Depends on** issues are closed. If one isn't, stop and say so.
3. At the end, run `scripts/run-tests.sh` (unit tests, plus UI tests where relevant)
   and make sure it's green. Then commit with a message that references the issue, for
   example `Scaffold the project (#2)`.
4. Record decisions in `docs/notes/` and update `docs/README.md`.
5. Ask Eric to close the issue and tick it in #20.
