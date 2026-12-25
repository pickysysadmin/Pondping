# Which tests run before a commit

Written 2026-12-24. Eric's decision: a commit runs the tests that fit the change, and the full suite runs before a
release. The full suite had grown to over an hour of waiting for each issue.

## Where the time went

Measured on 2026-12-24, on the MacBook Air:

| Run | Time |
|---|---|
| Unit, iPhone (1,128 tests) | 3 min |
| Unit, Mac | 3 min |
| UI, iPhone (73 tests) | 29 min |
| UI, iPad | 28 min |

`CLAUDE.md` asked for UI tests "where relevant". That was too vague, so sessions ran all of them, for a change to
sync too.

## The rule

| When | What |
|---|---|
| Before a commit | `scripts/run-tests.sh changed` |
| The same, when the layout differs on the iPad | `scripts/run-tests.sh changed both` |
| Before a release, and about once a week or after a batch of issues | `scripts/run-tests.sh all both`, then `unit mac`, and `ui mac` with Eric at the machine |

`changed` runs, for everything that isn't on `origin/main` yet:

- **every rule check**;
- **every unit test on the iPhone**, not only related ones. They take 3 minutes and find what nobody thought was
  related;
- **every unit test on the Mac** as well, if a changed file has Mac code or the project file changed;
- **only the UI tests that cover the changed files**, picked by the table in `scripts/ui-tests-for.sh`.

Documents and scripts alone run just the rule checks.

## The table

- **Sync, storage, networking and push pick no UI tests**, apart from a few files that decide where a tap or a link
  goes. Their behaviour is covered by unit tests.
- **A file under `Features/`, `App/` or `Design/` without a line of its own gets a basic set** of about a minute and
  a half. A new screen should get its own line, with its own test class.
- **A name that no longer exists stops the script.** `xcodebuild` would run no test for it, and that looks green.
- `DRY=1 scripts/run-tests.sh changed` shows the choice without running anything.

## What it costs

A change can break a screen that isn't in its line of the table, and nobody notices until the next full run. That's why
the full run is weekly and not only before a release: with one commit an issue, a week's commits are few enough to
search. **A UI test that fails there and should have been picked gets added to the table.**

A failure in a full run that the commit didn't cause is filed as an issue, as #141 was.

## Not done

- **Simulators side by side.** Two at once have overheated this Mac.
- **`WORKERS=2` for the full run.** `04-gentle-test-runs.md` measured it slower for 4 tests, but 37% faster for
  Pondscroll's 43. With 73 tests here it's worth measuring again.
