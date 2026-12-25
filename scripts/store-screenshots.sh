#!/bin/zsh
#
# The App Store and website screenshots (#142), in light and dark. Adapted from
# Pondscroll's scripts/store-screenshots.sh.
#
# Usage:
#   scripts/store-screenshots.sh           # iPhone, then iPad
#   scripts/store-screenshots.sh iphone    # one device
#   scripts/store-screenshots.sh ipad
#   scripts/store-screenshots.sh mac       # needs Eric at the machine
#
# The app shows the made-up messages in StoreScreenshotFixture.swift, so no
# server or account is involved, nothing needs redacting, and nothing in this
# Mac's own Pondping is read or changed.
#
# Shots land in docs/appstore/screenshots/<device>/<light|dark>/, or in
# $SHOTS_DIR for a trial run that leaves the committed set alone. Add SHRINK=0
# to a trial: compressing the PNGs takes longer than taking them. They're the
# sizes App Store Connect takes: 6.9" iPhone (1320x2868), 13" iPad in landscape
# (2752x2064) and 2880x1800 for the Mac.
#
set -u
cd "$(dirname "$0")/.."

SHOTS_DIR="${SHOTS_DIR:-docs/appstore/screenshots}"
# The newest iOS installed, as in run-tests.sh.
SIM_OS="${SIM_OS:-$(xcrun simctl list runtimes available | awk '$1 == "iOS" { print $2 }' | sort -V | tail -1)}"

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

run_test() { # destination, bundle
  TEST_RUNNER_PONDPING_SCREENSHOTS=1 \
  xcodebuild test -quiet -scheme Pondping -destination "$1" \
    -parallel-testing-enabled NO \
    -only-testing:PondpingUITests/StoreScreenshotTests \
    -resultBundlePath "$2"
}

capture() {
  local device=$1 name sim other rc
  local bundle="TestResults/screenshots-$device-$(date +%Y%m%d-%H%M%S).xcresult"
  mkdir -p TestResults
  case "$device" in
    iphone) name="iPhone 18 Pro Max" ;;
    ipad)   name="iPad Pro 13-inch (M5)" ;;
    mac)    print "== Mac"
            run_test platform=macOS "$bundle" || { print -u2 "test failed: $bundle"; return 1; }
            export_shots "$bundle" mac; return ;;
  esac
  sim="$(sim_udid "$name")"
  [[ -n "$sim" ]] || { print -u2 "no '$name' simulator on iOS $SIM_OS"; return 2; }
  print "== $name ($sim)"

  # One simulator at a time: this is a fanless MacBook Air (run-tests.sh, rule 5).
  for other in $(xcrun simctl list devices booted | grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}'); do
    [[ "$other" != "$sim" ]] && xcrun simctl shutdown "$other" >/dev/null 2>&1
  done
  xcrun simctl bootstatus "$sim" -b >/dev/null 2>&1
  xcrun simctl status_bar "$sim" override --time "9:41" \
    --batteryState charged --batteryLevel 100 \
    --wifiBars 3 --cellularMode active --cellularBars 4 --dataNetwork 5g

  run_test "platform=iOS Simulator,id=$sim" "$bundle"; rc=$?

  # Whatever the outcome, leave the simulator as it was.
  xcrun simctl status_bar "$sim" clear 2>/dev/null
  xcrun simctl ui "$sim" appearance light 2>/dev/null
  xcrun simctl shutdown "$sim" 2>/dev/null
  (( rc == 0 )) || { print -u2 "test failed: $bundle"; return 1; }
  export_shots "$bundle" "$device"
}

# Copies a run's shots to $SHOTS_DIR/$2/<light|dark>/, then pads (Mac) and
# compresses them.
export_shots() {
  local bundle=$1 device=$2 theme out
  local raw="${bundle%.xcresult}"
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$raw" >/dev/null || return 1
  for theme in light dark; do
    out="$SHOTS_DIR/$device/$theme"
    rm -rf "$out"; mkdir -p "$out"
    python3 -I - "$raw" "$out" "$theme" <<'PY' || return 1
import json, os, re, shutil, sys
raw, out, theme = sys.argv[1:]
count = 0
for test in json.load(open(os.path.join(raw, "manifest.json"))):
    if "test" + theme.capitalize() not in test["testIdentifier"]:
        continue
    for a in test.get("attachments", []):
        # "03-message_0_<uuid>.png" -> "03-message.png". XCTest's own
        # attachments don't start with a number.
        stem = a["suggestedHumanReadableName"].split("_")[0]
        if re.match(r"\d\d-", stem):
            shutil.copy(os.path.join(raw, a["exportedFileName"]), os.path.join(out, stem + ".png"))
            count += 1
print(f"  {theme}: {count} shots")
sys.exit(0 if count else 1)
PY
    [[ "$device" == mac ]] && pad "$out" "$theme"
    shrink "$out"
  done
}

# A Mac shot is a window, which is never exactly 16:10, so it's scaled to fit
# 90% of a 2880x1800 canvas, the largest Mac size App Store Connect takes. The
# colours match StoreScreenshotTests.padColor.
pad() {
  local f w h nw nh color=E9EEF3
  [[ "$2" == dark ]] && color=2A2E33
  for f in "$1"/*.png; do
    w=$(sips -g pixelWidth "$f" | awk '/pixelWidth/ {print $2}')
    h=$(sips -g pixelHeight "$f" | awk '/pixelHeight/ {print $2}')
    read -r nw nh <<< "$(python3 -I -c "w,h=$w,$h; f=min(2592/w,1620/h); print(round(w*f), round(h*f))")"
    sips --resampleHeightWidth "$nh" "$nw" "$f" >/dev/null
    sips -p 1800 2880 --padColor "$color" "$f" >/dev/null
  done
}

# Lossless, about a third smaller. The colour profile stays, because zopflipng
# drops it by default and the Mac shots are Display P3. Skipped without
# zopflipng (`brew install zopfli`).
shrink() {
  [[ "${SHRINK:-1}" == 0 ]] && return 0
  command -v zopflipng >/dev/null || { print "  zopflipng not installed; shots left uncompressed"; return 0; }
  local f i=0
  for f in "$1"/*.png; do
    zopflipng -y --keepchunks=iCCP,sRGB,gAMA,cHRM,pHYs "$f" "$f" >/dev/null 2>&1 &
    (( ++i % 4 == 0 )) && wait
  done
  wait
}

case "${1:-all}" in
  all)             capture iphone && capture ipad ;;
  iphone|ipad|mac) capture "$1" ;;
  *) print -u2 "usage: $0 [all|iphone|ipad|mac]"; exit 2 ;;
esac
