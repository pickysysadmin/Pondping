#!/bin/zsh
#
# Runs Pondping's tests the way this machine needs them run, and keeps the
# evidence when something fails. Adapted from Pondscroll's scripts/run-tests.sh
# (#2), which explains the lessons in more detail. In short:
#
#   1. Xcode sizes parallel workers from `hw.ncpu`, which is 10 here, but this
#      is a fanless MacBook Air with four performance cores. Five simulator
#      clones thrash and make performance tests report host load rather than
#      the app. UI tests run on $WORKERS (default 2) workers.
#
#   2. PondpingTests is marked non-parallelizable in Pondping.xctestplan,
#      because network tests stub a shared URLProtocol. Passing
#      `-parallel-testing-enabled YES` on the command line would override the
#      plan, so this script never passes it.
#
#   3. A failure's message lives in the result bundle, not in stdout, and Xcode
#      only keeps a couple of bundles in DerivedData. Every run here gets its
#      own timestamped bundle in TestResults/ that nothing overwrites.
#
#   4. Test plans carry no destinations, so an iPad-only UI test skips on the
#      iPhone and reports green without having run. Use `both` for a full check.
#
# Usage:
#   scripts/run-tests.sh                 # UI tests, iPhone
#   scripts/run-tests.sh ui ipad         # UI tests, iPad
#   scripts/run-tests.sh ui both         # UI tests, iPhone then iPad
#   scripts/run-tests.sh unit            # unit tests, iPhone simulator
#   scripts/run-tests.sh unit mac        # unit tests, macOS
#   scripts/run-tests.sh all             # unit then UI, iPhone
#   scripts/run-tests.sh all both        # the full pre-release sweep
#   REPEAT=5 scripts/run-tests.sh ui     # repeat, keeping every bundle
#
set -u
cd "$(dirname "$0")/.."

TARGETS="${1:-ui}"
DEVICES="${2:-iphone}"
REPEAT="${REPEAT:-1}"
WORKERS="${WORKERS:-2}"

# `both` is iPhone then iPad, the two destinations that between them run every
# UI test in the target. macOS stays opt-in: UI tests there need someone signed
# in at the machine to grant automation permission.
[[ "$DEVICES" == "both" ]] && DEVICES="iphone ipad"

# The runtime the simulators come from, which is the deployment target. Device
# names repeat across installed runtimes, so a name alone is ambiguous: each
# device is resolved to this runtime's UDID instead.
SIM_OS="${SIM_OS:-27.0}"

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
preboot() {
  [[ -z "$SIM" ]] && return 0
  print "booting $SIM…"
  xcrun simctl bootstatus "$SIM" -b >/dev/null 2>&1
}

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
  # Only the UI target is parallelizable. Never pass the flag for the unit
  # target, because it would override the test plan's serial setting.
  [[ "$parallel" == "yes" ]] && flags=(-maximum-parallel-testing-workers "$WORKERS")

  print "\n=== $target on $DEVICE  ->  $bundle"
  xcodebuild test -scheme Pondping -destination "$DESTINATION" \
    -only-testing:"$target" "${flags[@]}" \
    -resultBundlePath "$bundle" > "$RESULTS/${label}.log" 2>&1
  # `rc`, not `status`: zsh makes `status` a read-only alias for `$?`.
  local rc=$?
  report "$bundle"
  [[ $rc -ne 0 ]] && print "  xcodebuild exited $rc. Full log: $RESULTS/${label}.log"
  return $rc
}

case "$TARGETS" in
  ui|unit|all) ;;
  *) print -u2 "unknown target '$TARGETS' (want: ui, unit, all)"; exit 2 ;;
esac

# Devices outermost, so a sweep boots each simulator once rather than once per
# repeat. A failure on one device does not stop the next.
overall=0
for DEVICE in ${=DEVICES}; do
  resolve_device "$DEVICE"
  preboot
  for i in $(seq 1 "$REPEAT"); do
    stamp="$(date +%Y%m%d-%H%M%S)-$DEVICE-$i"
    case "$TARGETS" in
      ui)   run_one PondpingUITests yes "ui-$stamp"   || overall=1 ;;
      unit) run_one PondpingTests   no  "unit-$stamp" || overall=1 ;;
      all)  run_one PondpingTests   no  "unit-$stamp" || overall=1
            run_one PondpingUITests yes "ui-$stamp"   || overall=1 ;;
    esac
  done
done

print "\nbundles kept in $RESULTS/. They are gitignored, so delete them when you're done."
exit $overall
