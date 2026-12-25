#!/bin/zsh
#
# Runs Pondping's tests the way this machine needs them run, and keeps the
# evidence when something fails. Adapted from Pondscroll's scripts/run-tests.sh
# (#2), which explains the lessons in more detail. In short:
#
#   1. Xcode sizes parallel workers from `hw.ncpu`, which is 10 here, but this
#      is a fanless MacBook Air with four performance cores. Five simulator
#      clones thrash and make performance tests report host load rather than
#      the app. UI tests run on $WORKERS workers, default 1: on 2026-11-26 two
#      workers were both slower and hotter than one for the 4-test UI suite,
#      because cloning the simulator cost more than parallelism saved
#      (docs/notes/04-gentle-test-runs.md). Revisit with #17.
#
#   2. PondpingTests is marked non-parallelizable in Pondping.xctestplan,
#      because network tests stub a shared URLProtocol, and `.serialized` only
#      orders tests within a suite, not across suites. Passing
#      `-parallel-testing-enabled YES` on the command line would override the
#      plan, so this script never passes it. A red unit run under parallel
#      workers isn't evidence of a regression: re-run it serially first.
#
#   3. A failure's message lives in the result bundle, not in stdout, and Xcode
#      only keeps a couple of bundles in DerivedData. Every run here gets its
#      own timestamped bundle in TestResults/ that nothing overwrites.
#
#   4. Test plans carry no destinations, so an iPad-only UI test skips on the
#      iPhone and reports green without having run. Use `both` for a full check.
#
#   5. One simulator up at a time. On 2026-11-08 Pondscroll's back-to-back runs
#      with two simulators booted (and xcodebuild cloning each) overheated the
#      machine and crashed unrelated system processes. Before each device this
#      script shuts down every other simulator, and it shuts the device down
#      when it's done. The unit target runs with `-parallel-testing-enabled NO`,
#      so there's no clone at all.
#
#   6. macOS UI tests need Eric at the machine to grant the automation
#      permission. "Timed out while enabling automation mode" means nobody
#      answered the prompt. It doesn't mean macOS can't be tested.
#
# Usage:
#   scripts/run-tests.sh changed         # before a commit: see rule 8
#   scripts/run-tests.sh changed both    # the same, with its UI tests on the iPad too
#   DRY=1 scripts/run-tests.sh changed   # only say what it would run
#   BASE=HEAD~3 scripts/run-tests.sh changed   # changes since another commit
#   scripts/run-tests.sh                 # UI tests, iPhone
#   scripts/run-tests.sh ui ipad         # UI tests, iPad
#   scripts/run-tests.sh ui both         # UI tests, iPhone then iPad
#   scripts/run-tests.sh unit            # unit tests, iPhone simulator
#   scripts/run-tests.sh unit mac        # unit tests, macOS
#   scripts/run-tests.sh all             # unit then UI, iPhone
#   scripts/run-tests.sh all both        # the full pre-release sweep
#   scripts/run-tests.sh ui mac          # UI tests, macOS (Eric must be present)
#   REPEAT=5 scripts/run-tests.sh ui     # repeat, keeping every bundle
#   WORKERS=2 scripts/run-tests.sh ui    # UI tests on two simulator clones
#   GENTLE=1 scripts/run-tests.sh ui     # slower, cooler: see rule 7
#   DEEP=1 scripts/run-tests.sh ui       # adds #23's deep-scroll test
#   ONLY=PondpingUITests/AccessibilityTests scripts/run-tests.sh ui
#                                        # one class or test (space-separated
#                                        # for several), within the target
#
#   7. GENTLE=1 trades speed for heat. macOS has no hard CPU cap (no cgroups,
#      and `nice` only reorders work, it doesn't limit it), so this lowers
#      priority instead, which on Apple silicon mostly moves work onto the six
#      efficiency cores:
#        - xcodebuild runs under `taskpolicy -c utility` with `-jobs 3`, so the
#          compile uses three cores rather than ten, and its children inherit
#          the clamp.
#        - The simulator isn't a child of xcodebuild (CoreSimulator launches
#          it), and its daemons don't inherit a mark on `launchd_sim`. So a
#          watcher marks every new descendant of the booted `launchd_sim` with
#          `taskpolicy -b` every few seconds, except the ones a UI test talks
#          to (accessibility, testmanagerd, the runner, the app, SpringBoard,
#          backboardd). Marking those too failed the runner on an AX timeout.
#        - One worker, so there's no clone.
#        - The PerformanceTests classes are skipped, since their budgets
#          assume full speed (#17).
#      Measured on 2026-11-26: see docs/notes/04-gentle-test-runs.md.
#
#   8. `changed` is for a commit, and `all both` for a release. The full UI suite
#      takes about half an hour a device, so `changed` runs every rule check and
#      unit test, the unit tests on the Mac too if a changed file has Mac code,
#      and only the UI tests scripts/ui-tests-for.sh picks for the changed files.
#      "Changed" is anything not on origin/main yet, committed or not. With
#      nothing but documents changed, it runs the rule checks alone.
#      docs/notes/87-tests-before-a-commit.md.
#
set -u
cd "$(dirname "$0")/.."

TARGETS="${1:-ui}"
DEVICES="${2:-iphone}"
REPEAT="${REPEAT:-1}"
WORKERS="${WORKERS:-1}"
GENTLE="${GENTLE:-0}"
[[ "$GENTLE" == "1" ]] && WORKERS=1

# `both` is iPhone then iPad, the two destinations that between them run every
# UI test in the target. macOS stays opt-in: UI tests there need someone signed
# in at the machine to grant automation permission.
[[ "$DEVICES" == "both" ]] && DEVICES="iphone ipad"

# The runtime the simulators come from: the newest iOS installed, or SIM_OS=27.0
# to pick one. It was fixed at the deployment target (27.0) until this Mac no longer
# had that runtime, and every simulator run stopped. Device names repeat
# across installed runtimes, so a name alone is ambiguous: each device is
# resolved to this runtime's UDID instead.
SIM_OS="${SIM_OS:-$(xcrun simctl list runtimes available | awk '$1 == "iOS" { print $2 }' | sort -V | tail -1)}"

# The UDID of the simulator called $1 on iOS $SIM_OS, or nothing.
sim_udid() {
  xcrun simctl list devices available | awk -v header="-- iOS $SIM_OS --" -v name="$1 (" '
    /^-- / { inRuntime = ($0 == header); next }
    inRuntime {
      line = $0; sub(/^ +/, "", line)
      if (index(line, name) == 1 && match(line, /\([0-9A-F]+(-[0-9A-F]+)+\)/)) {
        print substr(line, RSTART + 1, RLENGTH - 2); exit
      }
    }'
}

# Sets DESTINATION and SIM for one device, and rejects an unknown or missing one
# before any test runs rather than partway through a sweep. SIM is the UDID.
resolve_device() {
  local name
  case "$1" in
    iphone) name="iPhone 17" ;;
    ipad)   name="iPad Pro 11-inch (M5)" ;;
    mac)    DESTINATION='platform=macOS'; SIM=""; return 0 ;;
    *) print -u2 "unknown device '$1' (want: iphone, ipad, mac, both)"; return 2 ;;
  esac
  SIM="$(sim_udid "$name")"
  if [[ -z "$SIM" ]]; then
    print -u2 "no '$name' simulator on iOS $SIM_OS"
    return 2
  fi
  DESTINATION="platform=iOS Simulator,id=$SIM"
}
for device in ${=DEVICES}; do resolve_device "$device" || exit 2; done

RESULTS="TestResults"
mkdir -p "$RESULTS"

# Pre-boot. xcodebuild loses the race against a cold simulator and fails the
# runner with "Application failed preflight checks", which reads like a real
# failure and is not one.
#
# Any other booted simulator is shut down first (rule 5).
preboot() {
  [[ -z "$SIM" ]] && return 0
  local other
  for other in $(xcrun simctl list devices booted | grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}'); do
    [[ "$other" != "$SIM" ]] && { print "shutting down $other…"; xcrun simctl shutdown "$other" >/dev/null 2>&1; }
  done
  print "booting $SIM…"
  xcrun simctl bootstatus "$SIM" -b >/dev/null 2>&1
}

# Shut the device down when it's done, so a sweep never has two simulators up.
shutdown_sim() {
  [[ -z "$SIM" ]] && return 0
  print "shutting down $SIM…"
  xcrun simctl shutdown "$SIM" >/dev/null 2>&1
}

# GENTLE=1: marks every process the booted simulator runs as background
# priority, until it's killed. Each PID is marked once. New ones (the app, the
# test runner, a daemon started on demand) are picked up on the next pass.
SIM_WATCHER=""
start_sim_watcher() {
  [[ "$GENTLE" != "1" || -z "$SIM" ]] && return 0
  (
    typeset -A marked
    local root pid
    while true; do
      root="$(pgrep -f "launchd_sim.*$SIM" | head -1)"
      if [[ -n "$root" ]]; then
        # The whole tree, not only direct children, since some daemons fork
        # helpers. One `ps` per pass rather than a `pgrep` per process, so the
        # watcher doesn't become load of its own.
        for pid in $(ps -A -o pid=,ppid= | awk -v root="$root" '
            { parent[$1] = $2 }
            END {
              for (p in parent) {
                q = p
                while (q != "" && q != root && q != 1 && q != 0) q = parent[q]
                if (q == root) print p
              }
              print root
            }'); do
          if [[ -z "${marked[$pid]-}" ]]; then
            local name="$(ps -o comm= -p "$pid" 2>/dev/null)"
            # launchd_sim starts each process as `xpcproxy`, which then execs
            # the real program under the same PID, and a mark survives the
            # exec. So a PID still named xpcproxy is left for the next pass.
            [[ "$name" == *xpcproxy* || -z "$name" ]] && continue
            # The processes a UI test talks to stay at normal priority. With
            # everything marked, the accessibility server starved and the
            # runner failed with "Timed out waiting for AX loaded
            # notification" (2026-11-26).
            if [[ "$name" == *(Accessibility|accessibility|testmanagerd|XCTest|-Runner|Pondping.app|backboardd|SpringBoard)* ]]; then
              taskpolicy -B -p "$pid" 2>/dev/null
            else
              taskpolicy -b -p "$pid" 2>/dev/null
            fi
            marked[$pid]=1
          fi
        done
      fi
      sleep 3
    done
  ) &
  SIM_WATCHER=$!
}

stop_sim_watcher() {
  [[ -n "$SIM_WATCHER" ]] && kill "$SIM_WATCHER" 2>/dev/null
  SIM_WATCHER=""
}
trap stop_sim_watcher EXIT INT TERM

# Reports what actually ran, read from the bundle rather than from stdout,
# because stdout drops the odd result line and that looks exactly like a
# skipped test.
report() {
  xcrun xcresulttool get test-results summary --path "$1" --compact 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("  could not read the result bundle"); raise SystemExit(1)
print("  total {} | passed {} | failed {} | skipped {}".format(
    d.get("totalTestCount"), d.get("passedTests"),
    d.get("failedTests"), d.get("skippedTests")))
for f in d.get("testFailures", []):
    print("  FAILED  {}\n          {}".format(
        f.get("testName"), (f.get("failureText") or "").strip()))
'
}

run_one() { # target, parallel(yes/no), label
  local target="$1" parallel="$2" label="$3"
  local bundle="$RESULTS/${label}.xcresult"
  local flags=()
  # Only the UI target runs in parallel, on at most $WORKERS clones. The unit
  # target, and a UI run with WORKERS=1, run in the booted simulator itself
  # with no clone (rule 5).
  if [[ "$parallel" == "yes" && "$WORKERS" -gt 1 ]]; then
    flags=(-maximum-parallel-testing-workers "$WORKERS")
  else
    flags=(-parallel-testing-enabled NO)
  fi

  # ONLY narrows a run to the classes or tests it names (#17). Names outside
  # this target are dropped, so `all` with an ONLY for one target skips the
  # other target rather than running all of it.
  local selection=(-only-testing:"$target")
  if [[ -n "${ONLY:-}" ]]; then
    selection=()
    local name
    for name in ${=ONLY}; do
      [[ "$name" == "$target"/* ]] && selection+=(-only-testing:"$name")
    done
    if (( ${#selection} == 0 )); then
      print "\n=== $target skipped: ONLY names nothing in it"
      return 0
    fi
  fi

  # The deep-scroll test (#23) takes about 50 s a device for a feature few
  # readers reach, so it's opt-in: DEEP=1, or an ONLY that names it or its
  # class.
  if [[ "$target" == PondpingUITests && "${DEEP:-0}" != "1" && -z "${ONLY:-}" ]]; then
    flags+=(-skip-testing:PondpingUITests/PerformanceTests/testScrollingPastTheFirstPageLoadsOlderMessages)
  fi

  local wrapper=()
  if [[ "$GENTLE" == "1" ]]; then
    wrapper=(taskpolicy -c utility)
    flags+=(-jobs 3)
    # The performance tests' ceilings assume a machine at full speed (#17).
    flags+=(-skip-testing:"$target"/PerformanceTests)
  fi

  print "\n=== $target on $DEVICE  ->  $bundle"
  "${wrapper[@]}" xcodebuild test -scheme Pondping -destination "$DESTINATION" \
    "${selection[@]}" "${flags[@]}" \
    -resultBundlePath "$bundle" > "$RESULTS/${label}.log" 2>&1
  # `rc`, not `status`: zsh makes `status` a read-only alias for `$?`.
  local rc=$?
  report "$bundle"
  [[ $rc -ne 0 ]] && print "  xcodebuild exited $rc. Full log: $RESULTS/${label}.log"
  return $rc
}

case "$TARGETS" in
  ui|unit|all) ;;
  changed)
    if [[ -n "${ONLY:-}" || "$DEVICES" == *mac* ]]; then
      print -u2 "'changed' picks its own tests and adds the Mac itself (want: iphone, ipad, both; no ONLY)"
      exit 2
    fi ;;
  *) print -u2 "unknown target '$TARGETS' (want: changed, ui, unit, all)"; exit 2 ;;
esac

# What `changed` runs (rule 8).
UI_TESTS=""
UNIT_DEVICES=""
if [[ "$TARGETS" == "changed" ]]; then
  base="$(git merge-base HEAD "${BASE:-origin/main}")" || exit 2
  # Without renames, so a moved file counts under both its names.
  changed_files="$(git diff --name-only --no-renames "$base" && git ls-files --others --exclude-standard)" || exit 2
  if [[ -z "$changed_files" ]]; then
    print "nothing has changed since ${BASE:-origin/main}. BASE=<commit> compares with another."
    exit 0
  fi
  UI_TESTS="$(print -r -- "$changed_files" | scripts/ui-tests-for.sh)" || exit 1
  # Anything that goes into a build.
  if print -r -- "$changed_files" | grep -qE '^Pondping'; then
    UNIT_DEVICES="${DEVICES%% *}"
    while IFS= read -r file; do
      if [[ "$file" == Pondping.xcodeproj/* || "$file" == *(plist|entitlements) ]] \
        || { [[ "$file" == *.swift && -f "$file" ]] && grep -qE 'os\(macOS\)|AppKit' "$file"; }; then
        UNIT_DEVICES+=" mac"
        break
      fi
    done <<< "$changed_files"
  fi
  print "changed files: $(print -r -- "$changed_files" | wc -l | tr -d ' ')"
  print "unit tests on: ${UNIT_DEVICES:-none}"
  if [[ -n "$UI_TESTS" ]]; then
    print "UI tests on $DEVICES:"
    print -r -- "$UI_TESTS" | sed 's|^PondpingUITests/|  |'
  else
    print "UI tests: none"
  fi
  [[ "${DRY:-0}" == "1" ]] && exit 0
  [[ "$UNIT_DEVICES" == *mac* ]] && DEVICES+=" mac"
fi

# The hostile-server rule (#54) is a grep, so it runs before anything boots:
# a break fails in a second instead of after a simulator run.
if [[ "$TARGETS" != "ui" ]]; then
  scripts/check-network-rules.sh || exit 1
  # THREAT-MODEL.md's "Enforced:" pointers (#45): a renamed or moved function
  # fails here, not at the next audit.
  scripts/check-threat-model.sh || exit 1
  # Settled decisions no unit test can reach (#108): entitlements, plists, and
  # which code may call what.
  scripts/check-decisions.sh || exit 1
  # Every store fetch has a limit, pages, or says why it's bounded (#117).
  scripts/check-fetch-rules.sh || exit 1
  # Only WebOrigin reads a port or compares a host (#121).
  scripts/check-origin-rules.sh || exit 1
fi

# Devices outermost, so a sweep boots each simulator once rather than once per
# repeat. A failure on one device does not stop the next.
overall=0
for DEVICE in ${=DEVICES}; do
  # Nothing to run on this one, so don't boot it.
  if [[ "$TARGETS" == "changed" && " $UNIT_DEVICES " != *" $DEVICE "* && -z "$UI_TESTS" ]]; then continue; fi
  resolve_device "$DEVICE"
  preboot
  start_sim_watcher
  for i in $(seq 1 "$REPEAT"); do
    stamp="$(date +%Y%m%d-%H%M%S)-$DEVICE-$i"
    case "$TARGETS" in
      ui)   run_one PondpingUITests yes "ui-$stamp"   || overall=1 ;;
      unit) run_one PondpingTests   no  "unit-$stamp" || overall=1 ;;
      all)  run_one PondpingTests   no  "unit-$stamp" || overall=1
            run_one PondpingUITests yes "ui-$stamp"   || overall=1 ;;
      changed)
        if [[ " $UNIT_DEVICES " == *" $DEVICE "* ]]; then
          run_one PondpingTests no "unit-$stamp" || overall=1
        fi
        if [[ "$DEVICE" != "mac" && -n "$UI_TESTS" ]]; then
          ONLY="$UI_TESTS" run_one PondpingUITests yes "ui-$stamp" || overall=1
        fi ;;
    esac
  done
  stop_sim_watcher
  shutdown_sim
done

print "\nbundles kept in $RESULTS/. They are gitignored, so delete them when you're done."
exit $overall
