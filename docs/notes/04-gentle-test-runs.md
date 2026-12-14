# Gentle test runs (`GENTLE=1`)

Measured on 2026-11-26 on the fanless MacBook Air (4 performance and 6 efficiency
cores), after Eric asked whether tests could be held under about 80% CPU.

## Why there's no hard cap

macOS has no cgroups. `nice` only changes priority: with nothing else wanting the CPU,
a niced process still takes all of it. `cpulimit`-style tools pause and resume the process
many times a second, which XCUITest reads as an app that has stopped responding. The lever
that does work is **background priority** (`taskpolicy`). On Apple silicon it mostly keeps
work on the efficiency cores, so it runs slower and cooler.

## What `GENTLE=1` does

In `scripts/run-tests.sh` (rule 7):

- `xcodebuild` runs under `taskpolicy -c utility` with `-jobs 3`. The compile uses three
  cores rather than ten, and the compiler processes inherit the clamp.
- One worker, so there's no simulator clone.
- A watcher marks the booted simulator's processes as background (`taskpolicy -b -p`)
  every 3 s. That's needed because the simulator isn't a child of `xcodebuild`
  (CoreSimulator launches it), and its ~185 processes don't inherit a mark on
  `launchd_sim`.

Two things the watcher has to get right. Both made the first two gentle runs fail:

1. **Leave alone the processes a UI test talks to:** accessibility, `testmanagerd`, the
   runner, the app, SpringBoard and backboardd. With everything marked, the accessibility
   server starved and the runner failed with *"Timed out waiting for AX loaded
   notification"*.
2. **Skip PIDs still named `xpcproxy`.** `launchd_sim` starts every process as `xpcproxy`,
   which then execs the real program under the same PID, and a mark survives the exec.
   Marking at first sight therefore marked the runner too, and it crashed in
   `XCTWaiter handleStalledWait`. The watcher now waits a pass, and explicitly unmarks
   (`-B`) the exempt processes.

## Results

`scripts/bench-tests.sh` runs the iPhone UI suite (4 tests) once per mode. Each run starts
from a clean build with nothing booted, with a 2-minute cool-down between runs. "CPU" is
total user + sys as a share of all 10 cores, sampled every 2 s.

| Mode | Wall time | Average | Median | p90 | Over 80% for |
|---|---|---|---|---|---|
| 2 workers (the old default) | 140 s | 94% | 100% | 100% | 90% of the run |
| 1 worker (`WORKERS=1`, now the default) | 109 s | 74% | 74% | 100% | 34% |
| `GENTLE=1` | 288 s | 64% | 62% | 68% | 3% |

In the gentle run, the build and setup took about 144 s (about 35 s at normal priority)
and the tests about 128 s (69 s with one worker).

A second `WORKERS=1` run came out at 106 s, with an average of 55% and over 80% for 38%
of the run. So single runs vary by 10–20 points with the machine's state. Treat the
table as the shape, not exact figures.

## What it means

- **`GENTLE=1` meets the target.** It's under 80% almost the whole time (the 3% is the
  peak at the start, before the watcher's first pass and while `xcodebuild` starts up). It
  takes about 2.5 times as long as one worker.
- **Two workers is worse than one for a suite this size**: slower *and* hotter. Cloning
  the simulator costs more than four tests gain from running in parallel. So the default
  became 1 worker on 2026-11-26. `WORKERS=2` still works. Rerun
  `scripts/bench-tests.sh` when #17 grows the UI suite, and switch back if two workers
  win.
  For scale: on Pondscroll's 43-test UI suite the same day, two workers took 666 s against
  1052 s for one (37% faster), at a median of 45% CPU against 14%. Somewhere between 4 and
  43 tests, parallel starts to pay. `GENTLE=1` took 1107 s there, with a median of 22%,
  and was over 80% for 1% of the run.
- The mode is opt-in. Unit tests (`GENTLE=1 scripts/run-tests.sh unit`) get only the
  build clamp and the watcher, with no parallel workers to drop. macOS runs get only the
  build clamp, since there's no simulator.

## The first text field needs a second tap (#38)

In the full iPhone suite under `GENTLE=1`, `AccessibilityTests.testAddServerAndSubscribePassTheAudit`
failed in 2 of 3 runs with *"Neither element nor any descendant has keyboard focus"*, and
passed when run alone. `AccessibilityTests` runs first, so its Add Server field is the
first text field focused on the freshly booted simulator, and the app is still busy then:
the tap took 23 to 27 s to come back from its wait for idle.

**That first tap never gives the field focus.** The failed run's recording showed a cursor
in the field, but XCTest still reported no focus through all three of `typeText`'s
attempts. In the first run with the fix, the field reported no `hasKeyboardFocus` for the
whole 15 s after the first tap, and had it 4 s after a second tap. So waiting longer alone
wouldn't have fixed it.

`UITest.type(_:into:)` taps, waits up to 15 s for `hasKeyboardFocus` (the key XCTest's
own check uses), taps again if focus didn't come, waits again, and then types. Every test
that types uses it.
