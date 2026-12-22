# Checking THREAT-MODEL.md (#45)

`THREAT-MODEL.md` is what security audits and diff reviews read as the owner's statement of
what matters. Each invariant (I1–I27, I17a, G1–G4) ends with **Enforced:** and the files and
functions that keep it true. Auditors trust those pointers and spend their time elsewhere, so
a stale one is worse than a missing one: the rule may have moved, or gone, without anyone
noticing.

## `scripts/check-threat-model.sh`

It reads the text after each `Enforced:`, and for every backticked token:

- a **path** (has a `/` or a known extension) must exist, and a glob must match a file;
- a **name** after it must appear in that file as a whole word. Only identifiers are matched:
  `PushPayload.init?(userInfo:)` checks `PushPayload` and `init`. Argument labels aren't.

`scripts/run-tests.sh` runs it before every unit run, next to `check-network-rules.sh`. It's a
grep in zsh and awk, with no dependencies, and takes well under a second.

Two things follow from that:

- **Don't put prose tokens in backticks after a path inside `Enforced:`.** They're taken for
  names in that file. G4 said ``(run by `scripts/run-tests.sh` …)`` and then named
  `` `Data(contentsOf:)` ``, which the checker looked for in `run-tests.sh`. The backticks on
  the parenthetical came off.
- A name the code still has but no longer uses for the rule passes. The check catches
  renames and deletions, not a rule that quietly stopped holding. Tests catch that.

## Strict mode: every invariant pinned

Every invariant must be pinned, or the unit run fails. Pinned means a test, or a check in a
script, carries its tag as a whole comment line:

```swift
// THREAT-MODEL I15, I24
@Test("An external link waits for a tap, and then goes without the reader's credentials")
```

or `# THREAT-MODEL G2` above a check in `check-threat-model.sh` or `check-network-rules.sh`.
The tag goes above the doc comment and attributes. Tags are read from `PondpingTests/`,
`PondpingUITests/` and `scripts/`, because some rules can only be seen from a UI test (I22's
links) and some only from a script (I13, I25). Tag a test only when it would fail if the rule
broke, not when it merely touches the code. Every tag on 2026-12-18 was checked by breaking
the rule (the batches below).

A tag naming an invariant the model doesn't have also fails, so a typo or a removed invariant
can't leave a test claiming coverage. The checker's `MANUAL` list names the invariants only a
person can check, with why: today only I17a.

So a new invariant needs a tagged test or a check before the run goes green. Strict mode
replaced an earlier `--untested` option, which guessed coverage from function names. On
2026-12-18 it listed 14 invariants, most of them false alarms: tests that checked the
behaviour without naming the function the model pointed at.

### First gaps closed (2026-12-18)

The gaps the first pass found are closed. Each new test was checked by breaking the code it
guards, which made all five fail:

- **I4:** `pollDropsControlEvents`, a poll with `open` and `keepalive` lines.
- **I5:** `deleteAndClearStayInTheirTopic`, two topics sharing sequence IDs.
- **I9:** `singleMessageTakesOnlyItsID` (client) and `onlyMessageEvents` (the extension
  stores and shows only a `message` event).
- **I16:** `onlyWebURLs`, where `file:`, `ftp:` and `data:` attachment URLs aren't fetched,
  even on a tap. This one found a wrong pointer: the scheme check is in
  `AttachmentDownloader.attempt` and `PushAttachmentLoader.load`, not in
  `AttachmentFetcher.fetch`, which the model had named.
- **G2:** the checker itself fails on any mention of a package in `project.xcproj`, or a
  `Package.swift` or `Package.resolved` in the repository. A script that checks a rule
  carries the tag as `# THREAT-MODEL G2`. A tag only counts when it's the whole comment line.

## `// tap-rule:` markers (I19, I20)

A publisher's link opens only on the reader's tap (I20), and an `http` action is sent only
after the reader confirms it (I19). No unit test can see a tap or a dialog, and a UI test
would only cover the paths someone thought of. So the checker greps for every call that hands
a URL to the system (`ExternalURL.open`, `openURL(`, `NSWorkspace.shared.open`,
`UIApplication.shared.open`) or sends an action (`sendHTTPAction(`). Each needs
`// tap-rule: <why it only runs on a tap>` on its line or the one above. A new call made on
appear, on load or when a push arrives then fails the run until someone has written down why
it's safe. The tagged I20 tests cover the lookup by index.

## Batch 1 (2026-12-18): privacy, loudness and credentials

Tagged: I10 (`CriticalAlertsTests`), I19 (`MessageTextTests`, `HostileServerTests`), I26
(`PushRegistrarTests`, `RelayTargetsTests`). New tests: I23 `storedAttributes` (the Keychain
item is `AfterFirstUnlockThisDeviceOnly` in the shared group), I27 `relaySessionKeepsNothing`,
and user info and fragment cases for `normalizesURL`. An ephemeral session still has an
in-memory credential store, so I27's test checked only cookies and cache, which was all I27
promised until #97 (`58-private-sessions.md`).

Breaking one clause of each (I10's mute check, I19's redirect rule, I23's accessibility, I26's
mute filter and 200 cap, I27's cookie store and user-info check) failed 8 tests, at least one
per invariant.

Invariants that pass by a symbol name rather than a tag (I1–I3, I7, I10, I12–I14, I17, I19,
I21, I23, I25–I27, G1, G3, G4) haven't been checked the same way. Tagging them too would
let the name heuristic go.

## Batch 2 (2026-12-18): addresses, payloads, downloads and links

Tags only; the existing tests already cover every clause:

- **I1:** `NtfyServerTests` `normalises`, `rejects`.
- **I2:** `NtfyServerTests` `topicNames`, `topicURLs`, and the three `NtfyClientTests` that
  refuse a bad topic or sequence ID before any request.
- **I7:** `RelayTargetsTests` `parsesPayload`, `refusesMalformed`; `PushHandlerTests`
  `notRelay`.
- **I14:** four `AttachmentPolicyTests` on origins and taps, `AttachmentDownloaderTests`
  `externalLinks`, `PushAttachmentLoaderTests` `skips`.
- **I21:** the three `NtfyLinkTests` argument tables.

Breaking one clause of each (user info in a server address, the topic length, the hash shape,
the scheme and port in an attachment's origin, user info in a link) failed 7 tests, at least
one per invariant.

## Batch 3 (2026-12-18): limits, files and platform settings

- **Tagged:** I3 (`HostileServerTests` line cap), I12 (`NotificationActionsTests`), I17
  (four `AttachmentFilesTests`), I25 (`AppTransportSecurityTests`) and G3 (six
  `MessageCapTests`).
- **I17:** the simulator drops file protection classes, so the device-only check never ran
  there. `AttachmentFiles.protection` is no longer private, and `install` now also checks what
  it asks for, which runs on the simulator.
- **I13 and I25's build settings** are out of the unit tests' reach (the extension's own
  target, and `project.xcproj`). `check-threat-model.sh` requires the 15 s and 20 s timeouts,
  the ephemeral session, and `ENABLE_APP_SANDBOX` and `ENABLE_HARDENED_RUNTIME` set to `YES`
  for both targets, and none set to `NO`.

The break check failed tests for I3 (no line cap), I12 (four buttons), I17 (`..` allowed) and
G3 (no read-first pass), and the checker for I13 (a 60 s timeout) and I25 (hardened runtime
off).

ATS took three tries, and taught something. Adding `NSAllowsArbitraryLoads` next to
`NSAllowsLocalNetworking` changed nothing: the system ignores it while the local key is
present, so every ATS test passed, as it should. Removing the local key made the checker
fail on I25's pointer before any test ran. Setting the local key to false (arbitrary loads
still ignored) refused loopback, and the loopback test failed. So each way to weaken ATS is
caught by a test or by the checker. The ATS suite's doc comment and `31-ats-local-networking.md`
had said adding the key would fail the tests; both are corrected.

## G1 and G4 (2026-12-18)

**G1** is a `// log-rule:` marker check, sharing the function behind `// tap-rule:`. Any
`privacy: .public`, `%{public}`, `print`, `debugPrint`, `NSLog`, `dump` or `os_log` in app
or extension code needs a reason saying what the value is. Logger keeps an unmarked string
interpolation private, so only these can leak. The seven found were all safe: the router's
event case names, the extension's memory figures, `GenericReason` cases, and three `print`s
of seed errors in `UITestFixture`, which runs only on UI-test launches. A planted
`\(topic, privacy: .public)` failed the check.

**G4** is tags: the bounded-read tests in `NtfyClientTests`, all four `NetworkNumbersTests`,
the redirect and origin tests in `HostileServerTests`, `NtfyServerTests`' `acceptedBaseURL`,
and `# THREAT-MODEL G4` in `check-network-rules.sh`. Breaking one part of each clause (no
read limit, NaN clamped to 1, every redirect allowed, any reported base URL accepted) failed
16 tests, several per clause.

## How to judge the model

There's a lot in the file, but most of it is a map for audit agents. To judge it:

1. **Read the owner's part.** System, Principals, Assets, Wanted and Not wanted are about 80
   lines. For each Wanted entry: would I fix this if an audit reported it? For each Not
   wanted entry: would I be embarrassed if this were exploited? Then picture the worst
   headline about Pondping and check that a W covers it.
2. **Check that it's true.** That's this script, plus tests that pin each invariant.
3. **Check that it's complete.** The audit planner
   (`node ~/.claude/skills/security-audit/unit-review/plan-units.cjs --repo . --out <dir>`)
   reports `unmatched_paths`. Every way data gets in (network, push, links, pasted text,
   launch arguments, later App Intents or widgets) needs a principal and a surface.
4. **Check that it works.** Break one invariant on a throwaway branch (I14 or I15, say) and run
   an incremental audit against run-1's baseline. A good model gives a finding that cites
   the right W and I. Audits are heavy on this machine, so ask Eric first.

## Who changes the model

Since 2026-12-22 a session may update `THREAT-MODEL.md` without asking, and lists every change to it
at the end of its report (Eric's decision). Before that, any change to a rule needed his approval
first. The check scripts, the `MANUAL` list and the hook that guards them still do: a failing check
is fixed in the code. CLAUDE.md has the rule.
