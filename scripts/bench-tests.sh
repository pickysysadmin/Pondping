#!/bin/zsh
#
# Measures how hard a test run works the machine, so a change to how tests run
# (workers, GENTLE=1) is decided on numbers rather than feel. See
# docs/notes/04-gentle-test-runs.md for the 2026-11-26 results.
#
# Each mode runs `scripts/run-tests.sh <target> <device>` from a clean build
# with nothing booted, while `top` samples total CPU (user + sys, as a share of
# all cores) every 2 s. Modes run one after another with a cool-down between,
# never at the same time.
#
# Usage:
#   scripts/bench-tests.sh                       # ui iphone: workers2, workers1 (the default), gentle
#   scripts/bench-tests.sh ui iphone gentle      # just the named modes
#   COOLDOWN=60 scripts/bench-tests.sh
#
set -u
cd "$(dirname "$0")/.."

TARGET="${1:-ui}"
DEVICE="${2:-iphone}"
shift $(( $# < 2 ? $# : 2 ))
WANTED=("$@")
(( ${#WANTED} )) || WANTED=(workers2 workers1 gentle)
COOLDOWN="${COOLDOWN:-120}"

typeset -A ENVS
ENVS=(workers2 "WORKERS=2" workers1 "WORKERS=1" gentle "GENTLE=1")

OUT="TestResults/bench-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"

summarise() { # name, seconds, cpu file
  # `tail -n +2`: top's first sample covers the time since boot, not the run.
  tail -n +2 "$3" | sort -n | awk -v name="$1" -v secs="$2" '
    { v[++n] = $1; s += $1; if ($1 > 80) hi++ }
    END {
      if (n == 0) { printf "  %-9s %4ds  (no CPU samples)\n", name, secs; exit }
      printf "  %-9s %4ds  avg %3.0f%%  median %3.0f%%  p90 %3.0f%%  peak %3.0f%%  over 80%% for %d%% of the run\n",
        name, secs, s / n, v[int(n / 2) + 1], v[int(n * 0.9) + 1], v[n], 100 * hi / n
    }'
}

first=1
for name in $WANTED; do
  if [[ -z "${ENVS[$name]+set}" ]]; then
    print -u2 "unknown mode '$name' (want: ${(k)ENVS})"; exit 2
  fi
  (( first )) || { print "cooling down ${COOLDOWN}s…"; sleep "$COOLDOWN"; }
  first=0

  print "== $name ${ENVS[$name]}"
  xcrun simctl shutdown all >/dev/null 2>&1
  xcodebuild clean -scheme Pondping -destination 'generic/platform=iOS Simulator' >/dev/null 2>&1

  top -l 0 -s 2 -n 0 | awk '/^CPU usage/ { gsub("%", ""); print $3 + $5; fflush() }' \
    > "$OUT/$name.cpu" &
  sampler=$!

  start=$(date +%s)
  env ${=ENVS[$name]} scripts/run-tests.sh "$TARGET" "$DEVICE" > "$OUT/$name.out" 2>&1
  rc=$?
  secs=$(( $(date +%s) - start ))
  kill $sampler 2>/dev/null; pkill -f "top -l 0 -s 2 -n 0" 2>/dev/null
  wait $sampler 2>/dev/null

  { summarise "$name" "$secs" "$OUT/$name.cpu"; grep -E "total|FAILED" "$OUT/$name.out" | sed 's/^/    /'
    (( rc )) && print "    run-tests.sh exited $rc"; } | tee -a "$OUT/summary.txt"
done

print "\nsamples and logs in $OUT/"
