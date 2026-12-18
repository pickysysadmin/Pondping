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

`scripts/check-threat-model.sh --untested` also lists the invariants that no file in
`PondpingTests/` names. An invariant counts as named when a test says `THREAT-MODEL I14`, or
mentions one of its specific symbols (six characters or more, not a common verb such as
`handle`). It's advice and never fails the run.

It has **false alarms**. On 2026-12-18 it listed 14 invariants (I4–I6, I8, I9, I11, I15, I16,
I17a, I18, I20, I22, I24 and G2), but several have tests that check behaviour without naming
the function: redirects (I15) in `AttachmentFetcherTests` and `HostileServerTests`,
`message_clear` (I5) in `SyncEngineTests`, control events (I4) in `NtfyClientTests`. The
precise fix is to tag the test that pins each rule with a `// THREAT-MODEL I15` comment. Go
through the list once, tag what's covered, and what remains is the true gap. I17a (Quick Look)
can't be automated, and G2 (no package references) has no symbol to name.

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
