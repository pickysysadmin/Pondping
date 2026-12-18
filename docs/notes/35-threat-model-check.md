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

## `--untested`

`scripts/check-threat-model.sh --untested` also lists the invariants that no test covers.
An invariant counts as covered when a test is tagged with it (below), or a unit test
mentions one of its specific symbols (six characters or more, not a common verb such as
`handle`). It's advice and never fails the run.

It had **false alarms**: on 2026-12-18 it listed 14 invariants, but most of them had tests
that check the behaviour without naming the function the model points at. Redirects (I15),
for example, are tested in `AttachmentFetcherTests` and `HostileServerTests`. So each test
that pins a rule now carries a tag above its doc comment and attributes:

```swift
// THREAT-MODEL I15, I24
@Test("An external link waits for a tap, and then goes without the reader's credentials")
```

The checker reads tags from `PondpingTests/` and `PondpingUITests/`, because some rules can
only be seen from a UI test (I22's links). Tag a test only when it would fail if the rule
broke, not when it merely touches the code.

### What's still untested (2026-12-18)

With the tags in, `--untested` lists three:

- **I9:** nothing checks that `NtfyClient.message(id:topic:)` drops a line whose ID isn't the
  one asked for, or a control event.
- **I17a:** Quick Look's remote loads can only be checked by hand
  (`32-quick-look-remote-loads.md`).
- **G2:** no package references. It has no symbol to name; a grep of `project.xcproj` would
  pin it.

Some tagged invariants are only partly pinned. Their tagged tests cover the main rule but not
every clause:

- **I4:** bad lines are skipped (`pollSkipsBadLines`), but no poll fixture has a control
  event, so "control events are dropped from polls" is untested.
- **I5:** a stream routes by topic (`liveStream`), but no test has two subscriptions share a
  sequence ID, so "a clear or delete touches only that subscription" is untested.
- **I16:** the size caps are tested, but not that a non-`http(s)` attachment URL is refused.
- **I20:** a notification's view action is looked up by index (`responses`,
  `routerEvents`); "opens only on a tap" is a UI property that no test drives.

Invariants that pass by a symbol name rather than a tag (I1–I3, I7, I10, I12–I14, I17, I19,
I21, I23, I25–I27, G1, G3, G4) haven't been checked the same way. Tagging them too would
let the name heuristic go.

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
