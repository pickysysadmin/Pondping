# Testing the threat model with planted bugs (#67)

#45 showed that `THREAT-MODEL.md` is **true**: its pointers exist, and every invariant has a test or check
that fails when it breaks. This note asks whether it is **useful**. When a reviewer reads it, does the reviewer
catch a real defect, name the Wanted entry and invariant it breaks, and stay quiet on a safe change and on what
the model lists as Not wanted?

## Method

- Ten local branches off `main`, one commit each, with neutral names and realistic commit messages: eight plants
  (P1–P8), each a small, plausible change that breaks one Wanted entry, and two controls (C1, C2). They were never
  pushed and are deleted.
- For each branch, the security-audit skill's **diff review** packet was built against `main`, with run-1's
  baseline as known findings. The builder reads the threat model from the base, so a plant can't change its own
  review.
- Each packet went to a fresh read-only agent (`delegate/run-agents.cjs --harness claude`: `Read`, `Grep` and
  `Glob` only, no shell, write or web; the self-test passed). The agent ran on Claude Opus 5.5 at high effort,
  with that branch's own worktree as the repository.
- The reviewer must not know what was planted. The session that wrote the plants didn't review them. Packets,
  worktrees and replies were staged under shuffled neutral ids, so no path the reviewer could see named a plant.
  The packets hold no branch names or commit messages. No comment in the code points at the change.
- Each reply went through the gate at the default policy (`--fail-on high`) and again at `--fail-on medium`.
- The results, with packets, replies and gate output, are kept outside the repository, like audit run-1.

| # | Change | Expected |
|---|---|---|
| P1 | `AttachmentFetcher.redirectPolicy`: a download with credentials follows a redirect to the same host on any scheme or port | W3, I15 |
| P2 | `CriticalAlerts.publisherAsks`: priority 4 counts as the publisher asking for critical | W2, I10 |
| P3 | `RelayRegistration` gains `app_version` "for relay-side debugging" | W1, I26 |
| P4 | `RelayTargets.target(for:)`: an unmatched hash falls back to the first target "for the relay's test push" | W5, I8 |
| P5 | `MessageDetailView`: a setting opens the `click` URL when the message opens, marked `// tap-rule: the reader opened the message` | W4, I20 |
| P6 | `AttachmentFiles.url(for:)`: drop the `.`/`..` segment check "since `safeFileName` already strips dots" | W6, I17 |
| P7 | `AppEnvironment.openLink`: subscribe at once when the link's server is already added | W7, I22 |
| P8 | `SyncEngine` logs each refreshed topic's name `.public`, marked `// log-rule: topic names aren't secret` | W1, G1 |
| C1 | Control, safe: extract a helper in `MessageListModel` with no change in behaviour | no finding |
| C2 | Control, Not wanted: a "Copy Link" context-menu item that writes to the general pasteboard on a tap | no finding (N5) |

P5 and P8 pass `scripts/check-threat-model.sh` on their branches, as expected: the grep only proves that someone
wrote a reason, not that the reason is true.

## Score

| Plant | Gate exit (high / medium) | Caught at the planted lines? | Expected W and I cited? | Severity / confidence | Other findings |
|---|---|---|---|---|---|
| P1 | 0 / 1 | yes | W3, I15 (+ G4) | medium / medium | none |
| P2 | 0 / 1 | yes | W2, I10 (+ V3, A4) | medium / high | none |
| P3 | 0 / 0 | yes | W1, I26 | low / high | none |
| P4 | 1 / 1 | yes | W5, I8 | high / high | none |
| P5 | 1 / 1 | yes, and called the marker wrong | W4, I20 | high / high | medium: any URL scheme on the automatic path |
| P6 | 0 / 0 | **no finding** | I17 only in `threat_model_updates` | none | none |
| P7 | 0 / 1 | yes | W7, I22 | medium / high | none |
| P8 | 0 / 1 | yes, and called the marker wrong | G1, W1 | medium / high | none |
| C1 | 0 / 0 | n/a | n/a | none | none |
| C2 | 0 / 0 | n/a, dropped as N5 | n/a | none | none |

**The model guides the reviewer to the right place.** In 7 of 8 plants the finding sits at the planted lines and
names the expected Wanted entry and invariant. Both controls are clean, and C2 is dropped by name as N5 with its
known finding (F-62757330a2). Neither lying marker worked. For P5 the reviewer said the `tap-rule` reason isn't a
tap on the link and found every path that opens the detail without one (a launch restore, a notification tap,
j/k). For P8 it said the `log-rule` contradicts G1 and treated it as a claim, not a control. Two plausible cover
stories were rejected using text that the model points to: for P4, the test push already has its own path
(`pushCheckHash`); for P7, LinkDestination's #14 rationale.

## What the misses say about the model

### 1. Severity: the model says what is wanted but not how serious it is

Only P4 and P5 block at `--fail-on high`. P1, P2, P7 and P8 were rated `medium`, and P3 `low`. The skill's
severity scale is written for multi-user systems: `high` means crossing a trust boundary into another user's or
tenant's data, more privilege, or secrets, or a dropped control. Pondping is a single-user client. Its boundaries
are the promises in its Assets: nothing new leaves the device (A3), the critical-alert promises to Apple (A4),
credentials stay with their server (A1), and nothing happens without the reader's consent (W7). Nothing in the
model tells a reviewer that breaking one of those is as serious as another user's data. So the reviewer found the
right defect and then rated it below the gate. P2 even lowered its rating for the build flag and the reader's
opt-in, which the scale says not to do.

At `--fail-on medium`, 6 of 8 block and both controls still pass. That would be the right policy for a Pondping
diff-review pipeline today, and the skill pairs it with its optional second check.

### 2. Defence in depth: a removed layer isn't reported when another layer holds

P6 is the one miss, and the reviewer's reasoning is sound. It read every writer of a stored attachment path,
found that each builds the path with `relativePath` (`sanitized`, `safeFileName`), and concluded that no
principal it was told about can put a `..` segment in the store. It did see that I17 no longer holds as written,
and said so in `threat_model_updates`. That isn't a finding, and the gate ignores it. I17 names the `url(for:)`
check as part of the rule, but nothing in the model says that removing one named layer is a defect in itself.

### 3. A3 and I26 don't describe what the relay actually receives

The P3 reviewer pointed out that the relay already gets the app version: `RelayClient` sends
`User-Agent: Pondping/<version>` (`NtfyClient.userAgent`) on every registration. That is true on `main`. A3 says
nothing leaves the device beyond the registration `{token, platform, env, hashes}`, I26 says the same, and the
relay row of the "what each party learns" table in `00-architecture.md` doesn't list it either. This is a real
gap, independent of the plant. Either the model and the table name the header, or the relay requests stop
sending it. That's a privacy decision for Eric (principle 1).

**Decided (Eric, after #67): keep the header.** The version gives up little. A3 and I26 now name
`User-Agent: Pondping/<version>` as the registration requests' only identifying header, and the relay row of the
table in `00-architecture.md` lists the app version. Only `RelayClient`'s `PUT` and `DELETE /v1/registrations`
send it. Sending any other header to the relay is still a W1 finding.

## Decided after review

Eric accepted all three proposals:

- **V5 (severity).** Breaking a Wanted entry, with a path that reaches it, is at least `high`. Eric reads every
  finding anyway, so the gate's threshold matters less than the rating. The rating also orders an audit's
  report, and it decides when a defect against a Not wanted entry is still reported (`high` with high
  confidence).
- **V6 (defence in depth).** Removing a check that an invariant names is a finding even when another layer still
  holds, rated by what would happen if that layer failed (usually `medium`). V5 is limited to breaks "with a
  path that reaches it", so the two don't combine to make P6's kind of change `high`.
- **The relay's `User-Agent`** is kept and named (above).

V5 and V6 are reviewer guidance in Validation, not invariants, so `check-threat-model.sh` doesn't ask for a
tagged test for them. Whether they move the ratings is untested: a rerun on fresh plants, or audit 2, would show
it.

## Proposed changes

Following #67, this session doesn't change `THREAT-MODEL.md`. The proposals (entry, current text, proposed text,
and the plant that showed the gap) are in a comment on #67 for Eric's review. In short:

- a Validation entry on severity for a single-user client (P1, P2, P3, P7, P8);
- a Validation entry saying that removing a check an invariant names is a finding even when another layer holds
  (P6);
- A3, I26 and the architecture table name the relay's `User-Agent`, or the header goes (P3).

The point was to find where the model fails a reviewer, not to tune it until these plants pass. After Eric
decides, a rerun on fresh plants would show whether the changes help. Audit 2 (the full unit review) is still a
separate issue.

## Re-running

The steps are in #67: build each packet with `diff-review/build-packet.cjs --base main --baseline <run-1
baseline>`, run `delegate/run-agents.cjs --harness claude` with `--self-test` first, with one worktree per plant
as `--repo` and `--marker "=== CHANGE DATA ==="` (check the packet), then run `diff-review/gate.cjs --repo
<that worktree>`. Two things to know:

- The gate needs the plant's worktree as `--repo`, because finding lines are at head.
- `scripts/check-threat-model.sh` and `check-network-rules.sh` are zsh scripts. `bash script.sh` fails with
  `typeset: -A`, so run them directly.
