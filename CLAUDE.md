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
3. **Critical alerts keep the promises made to Apple.** They're off by default, opted
   into per topic by the reader, and only for the publisher's most urgent messages.
   They're never used for Pondping's own purposes, and any doubt means not critical. The
   rules are in `docs/notes/13-critical-alerts.md`. Read it before changing anything
   that decides how loud a notification is, and stop and ask before breaking one.

## Where things are

- **Roadmap:** the open issues, by milestone (`1.1` is next). The v1 roadmap,
  eric/Pondping#20, is closed, but its **Decisions** still apply to every session. Work one
  issue per session.
- **Architecture:** `docs/notes/00-architecture.md`. Read it before starting. The
  `docs/README.md` index lists the other notes.
- **Reference app:** Pondscroll (`~/Documents/Gitrepos/Pondscroll`) is the model for
  layout, design tokens, settings and test scripts. Before writing anything Pondscroll
  already has, read its version and copy and adapt it.
- **Push relay:** a separate repo, eric/Pondping-Relay (Cloudflare Worker + D1).
- **Website:** a separate repo, eric/Pondping-Website (`~/Documents/Gitrepos/Pondping-Website`),
  live at <https://pondping.pickysysadmin.ca>. When Eric says "the website", he means this
  one, not Pondscroll's. Every push to its `main` deploys the live site.
- **Issues** are on Forgejo at `git.pickysysadmin.ca`, which is also the git remote. It
  isn't GitHub, so `gh` doesn't work here. Use the `gt` CLI (gitea-cli 2.x, which
  replaced `tea`; see the global `gt` skill). It's logged in and picks the repo up from
  the remote. Its subcommand is singular (`gt issue`, not `issues`); check
  `gt issue <sub> --help` before using a new one.
  - `gt issue view <n> --comments` shows the body and comments, and
    `gt issue list --state all` lists issues.
  - `gt issue close <n>` closes an issue. Run `gt` writes in a call of their own, not
    chained with `git`, so the permission rule matches.
  - `gt issue create --title ... --body-file body.md` creates one. `--dry-run` shows the
    request without sending it.
  - `gt issue view <n>` renders markdown. For the raw body, including screenshot URLs,
    use `gt issue view <n> --json body -q .body`. To fetch an attachment, use the
    read-only token:
    `curl -s -H "Authorization: token $FORGEJO_RO_CLAUDE_TOKEN" https://git.pickysysadmin.ca/attachments/<uuid>`.
    Never echo the token.
- **License:** GPL-3.0-or-later, the same as Pondscroll. `CONTRIBUTING.md` carries the App
  Store distribution grant. Code borrowed from ntfy-ios (MIT) is compatible, and needs
  attribution in Acknowledgements.

## GitHub mirror

`github.com/pickysysadmin/Pondping` is the public, read-only mirror of this repo (Eric sets
it up on Forgejo). Forgejo is the main repository, and it's private.

- **Treat every push to `main` as public right away.** Never put secrets, or details of a
  security problem that isn't fixed and released yet, in a commit, its message or a doc.
- **A security fix waits off `main`**, because the app is on the App Store (since
  2026-12-27). Commit it, with its test and notes, to a `security/<issue>` branch on
  Forgejo, and leave the issue open. It's merged when Eric says the release with the fix is
  available. Until then `main` would tell everyone about a hole that readers can't update
  away from.
- Only `main` is mirrored (the push mirror's branch filter), so other branches stay
  private. Keep the filter: SECURITY.md promises that fixes are worked on in private.
- **Never merge or push on GitHub.** The mirror overwrites it. Public bug reports and pull
  requests arrive there. Read an outside pull request before building or testing it, and
  merge it here.
- Issue numbers in commits and docs (`#17`) mean Forgejo issues, not GitHub ones.
- `SECURITY.md` sums up the accepted risks in `THREAT-MODEL.md`. When one changes, check
  the other.
- If GitHub falls behind, look at `last_error` in
  `gt api repos/eric/Pondping/push_mirrors`. An expired GitHub token is the likely cause.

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

scripts/run-tests.sh changed     # before a commit: unit tests, plus the UI tests for what changed
scripts/run-tests.sh unit        # unit tests, iPhone simulator
scripts/run-tests.sh unit mac    # unit tests, macOS
scripts/run-tests.sh             # UI tests, iPhone
scripts/run-tests.sh ui both     # UI tests, iPhone then iPad
scripts/run-tests.sh all both    # everything, before a release
GENTLE=1 scripts/run-tests.sh    # slower and cooler: stays under ~80% CPU
ONLY=PondpingUITests/AccessibilityTests scripts/run-tests.sh ui ipad   # one class or test
scripts/bench-tests.sh           # measure CPU and wall time per mode
scripts/store-screenshots.sh     # App Store screenshots, iPhone and iPad (`mac` needs Eric)
```

**Before a commit, run `scripts/run-tests.sh changed` and nothing wider**
(`docs/notes/87-tests-before-a-commit.md`). The full UI suite takes half an hour a device, so
it's for releases and for Eric's weekly run.

- Use `changed both` only when the change lays out differently on the iPad.
- `changed` picks UI tests from the table in `scripts/ui-tests-for.sh`. A new screen or UI
  test class gets a line there in the same commit. If a change clearly affects a screen the
  table misses, add that too, rather than running the full suite.
- While working, run only the tests you need with `ONLY=`.
- Run `ui` or `all` without `ONLY` only when Eric asks, or for a release.

**Be gentle with the machine.** It's a fanless MacBook Air with four performance cores.
Back-to-back runs with two simulators up have overheated it and crashed unrelated system
processes.

- Run tests through `scripts/run-tests.sh`. It keeps one simulator up at a time, pre-boots
  it, shuts it down afterwards, and runs UI tests on 1 worker
  (`WORKERS=2` for two clones; one was faster and cooler for #5's suite).
- For a raw `xcodebuild test`, do the same by hand. Shut down every other simulator,
  pre-boot with `xcrun simctl bootstatus <udid> -b`, pass `-parallel-testing-enabled NO`
  for a run of one or a few tests, and shut the simulator down afterwards.
- **Never run two test runs at the same time**: no iPhone, iPad and Mac runs in
  parallel, and no second run started while one is going. Runs one after another are
  fine, as many as you need. Use `GENTLE=1` to keep a run under about 80% CPU
  (`docs/notes/04-gentle-test-runs.md`).
- Run macOS UI tests (`scripts/run-tests.sh ui mac`) only with Eric at the machine. "Timed
  out while enabling automation mode" means nobody answered the permission prompt. Ask
  whether he's there before writing macOS off.
- On macOS 27, `XCUIElement.tap()` is silently dropped. Press controls
  through `tapOrClick()` (`PondpingUITests/UITestSupport.swift`), which clicks on the Mac and
  taps everywhere else.
- Answer Apple API questions from the developer.apple.com doc JSON and Xcode's
  `RunCodeSnippet` before asking Eric to try something on a device.

- Builds must have **zero warnings**. The `appintentsmetadataprocessor` "Metadata
  extraction skipped" line is a tool log, not a build warning.
- Read results from the summary the script prints, which comes from the `.xcresult`
  bundle in `TestResults/`, not from scrolling xcodebuild output.
- Never pass `-parallel-testing-enabled YES`. It overrides the test plan, which keeps
  `PondpingTests` serial.
- Unit tests use Swift Testing (`@Suite`, `@Test`, `#expect`). UI tests are XCUITest
  classes marked `nonisolated`, with `@MainActor` on each test.

### Servers and devices for testing

Two ntfy servers are available, so test against a real one instead of guessing how ntfy
behaves:

- **The dev instance**, in the gitignored `.env` (`TEST_RUNNER_PONDPING_LIVE_SERVER`,
  `_TOPIC` and an admin `_TOKEN`). It exists for Pondping development and App Review, so
  publish, create users and topics, or wipe data as needed. Load it with
  `set -a; . ./.env; set +a`. Never echo the token, and keep the hostname, topics and
  credentials out of commits, notes and issues.
- **A throwaway server in Docker**, for custom server config, hostile input or a specific
  ntfy version. Docker Desktop is installed on this Mac; if the daemon isn't running,
  `open -a Docker` starts it.

  ```sh
  # The image has no cache directory, and ntfy exits at startup without the --tmpfs.
  docker run -d --rm --name pondping-ntfy --tmpfs /var/cache/ntfy \
    -p 127.0.0.1:8077:80 binwiederhier/ntfy \
    serve --base-url http://localhost:8077 --cache-file /var/cache/ntfy/cache.db \
    --attachment-cache-dir /var/cache/ntfy/attachments
  docker stop pondping-ntfy   # when done; --rm deletes it and its data
  ```

  The simulator and the Mac reach it at `http://localhost:8077`. A physical device needs
  the Mac's LAN address in both `--base-url` and `-p`, which exposes the server to the
  LAN, so stop it afterwards.

**Physical devices:** Eric can connect an iPad to this Mac for tests that need real
hardware (push, background refresh, memory limits). Check `xcrun devicectl list devices`
first, and ask Eric to connect it if it isn't there. Use a device only for what the docs,
`RunCodeSnippet` and the simulator can't answer.

### Xcode-provided skills and MCP tools

Xcode's agent skills, MCP tools and `xcodebuild` hook come from Apple's Claude Code plugin
`xcode@claude-plugins-official`, which loads as `xcode-integration`. It is installed at user
level, not in this repo. It links to the plugin Xcode generates for the installed build, so
it stays current across Xcode updates. Don't export or copy skills by hand, and don't add
`xcrun mcpbridge` as a separate MCP server: either would duplicate what the plugin provides.

- Xcode must be running, with "Allow External Agents to Use Xcode Tools" turned on in
  Settings > Intelligence. Open the project with `XcodeOpenWorkspace` before using the tools.
- The plugin's hook denies the first `xcodebuild` command in each session, as a reminder to
  prefer `BuildProject` and `XcodeRefreshCodeIssuesInFile`. Re-issue the command when you need
  `xcodebuild`, for example for the test runs above.
- Skills are named `xcode-integration:<name>`, for example `swiftui-specialist`, `xctrace`
  (profiling), `modernize-tests`, `localization` and `app-intents-specialist`.
- **`xcode-integration:device-interaction`**: use it to check a UI change on a simulator by
  hand: tap, type and take screenshots, with no XCUITest file. The flow is
  `DeviceInteractionStartWorkspaceSession`, then `DeviceInteractionInstallAndRun`, then
  `DeviceInteractionSynthesize`, then `DeviceInteractionEndSession`. The skill expects a
  subagent to do the tapping and typing.
  - An empty command captures a screenshot plus the UI hierarchy. Tap the hierarchy's
    `hitPoint` coordinates, not positions guessed from a screenshot.
  - `sender keyboard kbd <text>` types text, and it has to be the last command in a
    chain.
  - Without the skill loaded, every command except `t x y` is rejected, and the session
    can drop.
  - The test-parallelism rules above still apply: one simulator, shut down afterwards,
    and end the session when you're done.

## Code style

- Write `///` doc comments that explain **why**, not what: the constraint, the bug it
  prevents, the alternative that didn't work. Reference the issue number, for example
  `(#8)`.
- Follow Pondscroll's idioms. Views read from protocols and stores, not straight from a
  `ModelContext`. Use `#if os(macOS)` only where the platforms really differ.
- Logic borrowed from ntfy-ios (MIT) needs attribution in Acknowledgements.
- **The server may be hostile** (#54, `docs/notes/33-hostile-servers.md`). Every value
  from the network (a server, the relay, a publisher's message, a header) goes through:
  - **a bounded read**: `URLSession.boundedData`, never a bare `data(for:)`/`bytes(for:)`
    collected without a limit, or `Data(contentsOf:)` on a remote URL. Its `deadline` is
    wall-clock time, because idle timeouts never fire on a trickle. Work that visits
    servers in turn also needs `withDeadline` for each server (#81);
  - **a checked number conversion**: `Int64(clampingFloor:)`, `finiteClamped(to:)` or
    `wholeUnixSeconds` (`NetworkNumbers.swift`), never a bare `Int(x)`, `Int64(x)` or
    `Duration.seconds(x)` on a network value. Check integer arithmetic for overflow too;
  - **`SameOriginRedirect`** for a request that carries credentials or that the reader
    confirmed;
  - **the added origin** for anything that decides where credentials go, never a
    reported `base_url` except through `NtfyServer.acceptedBaseURL`;
  - **`WebOrigin`** to compare two addresses or show where one goes (#121,
    `docs/notes/78-web-origin.md`), never `URL.port` or `URL.host`.
    `scripts/check-origin-rules.sh` fails on one without
    `// origin-rule: <why it decides nothing>`.

  `scripts/check-network-rules.sh` (run by `run-tests.sh unit`) fails on a URLSession
  read, `contentsOf:` or non-literal `Duration` without `// network-rule: <reason>` on or
  above the line.
- **Every store fetch is bounded** (#117, `docs/notes/75-paged-fetches.md`). A server decides how many
  rows there are, so a `FetchDescriptor` has a `fetchLimit`, or the work goes through
  `ModelContext.forEachPage`. `scripts/check-fetch-rules.sh` (run by `run-tests.sh unit`) fails on
  any other without `// fetch-rule: <why it's bounded>` on or above the line. The reason has to be
  true, as for `network-rule`.
- **`THREAT-MODEL.md` is checked on every unit run** by `scripts/check-threat-model.sh`
  (`docs/notes/35-threat-model-check.md`):
  - Opening a URL or sending an `http` action needs `// tap-rule: <why it only runs on a
    tap>`. A value logged in the clear (`.public`, `print`, `NSLog`) needs
    `// log-rule: <what the value is>`.
  - Every invariant's "Enforced:" pointers must exist, so rename or move code and its
    pointer together.
  - Every invariant needs a `// THREAT-MODEL I15` tag on a test that fails when it breaks.
    A new invariant comes with its tagged test.
- **When a threat-model check fails, fix the code, not the model.** A failing check is a
  finding, so a session doesn't "fix" it by rewriting the rule it broke.
  - **Update `THREAT-MODEL.md` without asking** when the work calls for it (Eric's standing
    approval, 2026-12-22, which replaces "ask Eric first" in issues written before then).
    Name the change in the commit message, and **list every change to it at the end of the
    final report**, with the old and new wording of any rule. Say plainly when a promise got
    weaker or was removed.
  - **Ask Eric first, with the exact change, then stop:**
    - adding to the checker's `MANUAL` list
    - removing or moving a `// THREAT-MODEL` tag
    - loosening a check in `scripts/check-threat-model.sh` or `scripts/check-network-rules.sh`
  - **Allowed without asking, but named in the commit message:**
    - tagging a test that fails when its rule breaks (break the rule to check)
    - adding a `tap-rule`, `log-rule` or `network-rule` reason that is true. Writing one
      to get a call past the check is the same as loosening the check.
  - A Claude Code hook in `.claude/settings.json` asks Eric before any edit to the two check
    scripts or the hook itself. Don't work around it with another tool.

## Settled decisions

`docs/notes/` records what was decided and fixed, and why. Reading it when you touch the code
it covers is what stops a session from undoing an old fix or changing something already
settled.

- **Before changing existing behavior**, search `docs/notes/` for the file name, the symbol
  and any issue number cited in the code (for example `grep -rnw '#50' docs/notes`), and read
  the notes that match.
- **If the change would reverse a recorded decision or undo a fix, stop and ask Eric.** Name
  the note and say what has changed since. When Eric agrees, update the note in the same
  commit.
- **Every bug or vulnerability fix gets a test that fails if the fix is undone**, with the
  issue number in its comment. The test catches a regression when a session misses the note.

## Session workflow

1. Read `docs/notes/00-architecture.md`, `docs/README.md` (the index of settled
   decisions) and the **Decisions** in #20. Then read in full every note that covers the
   area this issue touches.
2. Check that the issue's **Depends on** issues are closed. If one isn't, stop and say so.
3. At the end, run `scripts/run-tests.sh changed` and make sure it's green. Don't run the
   full suite for a commit.
4. Record decisions in `docs/notes/` and update `docs/README.md`. A finding that changes
   future work also goes into the affected later issue, because the next session reads
   its own issue, not this one's notes.
5. Commit with a message that references the issue, for example `Scaffold the project
   (#2)`, then push to `origin main`. Keep one commit per issue, so a bad one can be
   reverted on its own.
6. Close the issue with `gt issue close <n>`.

Eric has approved steps 5 and 6 in advance: once the tests are green, commit, push to
`origin main` and close the issue without asking. For those actions this
overrides the `gt` skill's rule to ask first. It doesn't cover force pushes, history
rewrites, deleting branches or anything on GitHub, or pushing a security fix to `main`
before its release ("GitHub mirror", above).
