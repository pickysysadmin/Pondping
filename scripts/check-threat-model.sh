#!/bin/zsh
#
# Fails when THREAT-MODEL.md points at code that isn't there (#45).
#
# Every invariant (I1, I17a, G4, ...) ends with "Enforced:" and the files and
# functions that keep it true. Audits trust those pointers and look elsewhere,
# so a stale one is worse than none: the rule may have quietly moved or gone.
# This checks that each file exists and that each name after it still appears
# in that file as a whole word.
#
# It's a grep, not a parser, on purpose, like check-network-rules.sh: no
# dependencies, well under a second, and `scripts/run-tests.sh` calls it before
# every unit run. A name is matched by its identifiers only, so
# `PushPayload.init?(userInfo:)` checks `PushPayload` and `init`; argument labels
# aren't checked.
#
#   scripts/check-threat-model.sh            # check the pointers
#   scripts/check-threat-model.sh --untested # also list invariants no test names
#
# --untested is advice, not a failure. An invariant counts as tested when a test
# in PondpingTests/ or PondpingUITests/ is tagged with it (a `// THREAT-MODEL
# I15, I24` comment above the test), or a unit test names one of its specific
# symbols (six characters or more, not a common verb like `handle`). It's a
# hint where to look, not proof: a test can mention a name without pinning the
# rule.
#
set -u
cd "$(dirname "$0")/.."

MODEL=THREAT-MODEL.md
UNTESTED=0
[[ "${1:-}" == "--untested" ]] && UNTESTED=1

[[ -f "$MODEL" ]] || { print -u2 "$MODEL is missing."; exit 1; }

# One line per pointer: "<id>\t<path>\t<symbol>", with an empty symbol for the
# path itself. Only the text after "Enforced:" counts, so names in the rule's
# own wording (`.public`, `completeUntilFirstUserAuthentication`) aren't taken
# for pointers.
pointers="$(awk '
  function flush(   rest, tok, path) {
    if (id == "") return
    n = index(block, "Enforced:")
    if (n == 0) { print id "\t\t"; id = ""; return }
    rest = substr(block, n + 9)
    path = ""
    while (match(rest, /`[^`]+`/)) {
      tok = substr(rest, RSTART + 1, RLENGTH - 2)
      rest = substr(rest, RSTART + RLENGTH)
      if (tok ~ /^[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.*-]+)+$/ || tok ~ /^[A-Za-z0-9_.-]+\.(swift|plist|sh|xcproj|entitlements|md)$/) {
        path = tok; print id "\t" path "\t"
      } else if (tok ~ /^[A-Za-z_.][A-Za-z0-9_.?]*(\(.*\))?$/) {
        print id "\t" path "\t" tok
      }
    }
    id = ""
  }
  /^ *- (I[0-9]+[a-z]?|G[0-9]+) / {
    flush()
    match($0, /(I[0-9]+[a-z]?|G[0-9]+)/); id = substr($0, RSTART, RLENGTH)
    block = $0; next
  }
  id != "" && /^ +[^ -]/ { block = block " " $0; next }
  { flush() }
  END { flush() }
' "$MODEL")"

failures=0
fail() { print -u2 "$MODEL $1: $2"; failures=$((failures + 1)); }

typeset -A ids
typeset -A symbols   # id -> space-separated identifiers, for --untested
while IFS=$'\t' read -r id file sym; do
  [[ -z "$id" ]] && continue
  ids[$id]=1
  if [[ -z "$file" && -z "$sym" ]]; then
    fail "$id" "has no \"Enforced:\" pointers."
    continue
  fi
  if [[ -z "$file" ]]; then
    fail "$id" "\`$sym\` comes before any file."
    continue
  fi
  if [[ "$file" == *'*'* ]]; then
    matches=( ${~file}(N) )
    (( ${#matches} )) || fail "$id" "\`$file\` matches no file."
    continue
  fi
  if [[ ! -f "$file" ]]; then
    [[ -z "$sym" ]] && fail "$id" "\`$file\` doesn't exist."
    continue
  fi
  [[ -z "$sym" ]] && continue
  # `PushPayload.init?(userInfo:)` -> PushPayload init
  name="${sym%%\(*}"
  for part in ${(s:.:)name}; do
    part="${part%\?}"
    [[ -z "$part" ]] && continue
    if ! grep -qw -- "$part" "$file"; then
      fail "$id" "\`$part\` (from \`$sym\`) isn't in $file."
    else
      symbols[$id]="${symbols[$id]:-} $part"
    fi
  done
done <<< "$pointers"

# No package dependencies (CLAUDE.md, Stack). A package shows in the project
# as a package reference or product dependency, and a resolved one leaves
# Package.resolved behind; any of them fails here.
# THREAT-MODEL G2
if grep -qi 'package' Pondping.xcodeproj/project.xcproj; then
  fail G2 "Pondping.xcodeproj/project.xcproj mentions a package."
fi
for f in ${(f)"$(find . -path ./.git -prune -o \( -name Package.swift -o -name Package.resolved \) -print 2>/dev/null)"}; do
  [[ -n "$f" ]] && fail G2 "$f exists."
done

# Settings no unit test can reach: the extension's session lives in its own
# target (I13), and the sandbox and hardened runtime are build settings (I25).
# Each line must be there as written.
require() {  # <id> <file> <fixed string> [count]
  local n; n=$(grep -cF -- "$3" "$2" 2>/dev/null)
  (( n >= ${4:-1} )) || fail "$1" "$2 should have \`$3\`${4:+ ($4 times)}."
}
# THREAT-MODEL I13
NSE=PondpingNotificationService/NotificationService.swift
require I13 $NSE 'requestTimeout: TimeInterval = 15'
require I13 $NSE 'resourceTimeout: TimeInterval = 20'
require I13 $NSE 'URLSessionConfiguration.ephemeral'
require I13 $NSE 'configuration.timeoutIntervalForRequest = requestTimeout'
require I13 $NSE 'configuration.timeoutIntervalForResource = resourceTimeout'
# THREAT-MODEL I25
PROJECT=Pondping.xcodeproj/project.xcproj
require I25 $PROJECT '"ENABLE_APP_SANDBOX": "YES"' 2
require I25 $PROJECT '"ENABLE_HARDENED_RUNTIME": "YES"' 2
grep -qE '"ENABLE_(APP_SANDBOX|HARDENED_RUNTIME)": "NO"' $PROJECT && fail I25 "$PROJECT turns the sandbox or hardened runtime off."

# Calls a grep can find but not judge: each needs a reason, on its line or the
# one above, as `// <marker>: <reason>`. A new one fails here until someone has
# written down why it's safe.
marked() {  # <id> <marker> <pattern> <what it does>
  local hit f rest n text above
  while IFS= read -r hit; do
    [[ -z "$hit" ]] && continue
    f="${hit%%:*}"; rest="${hit#*:}"; n="${rest%%:*}"; text="${rest#*:}"
    [[ "$text" =~ '^[[:space:]]*//' ]] && continue
    [[ "$text" == *"func sendHTTPAction("* ]] && continue
    above=""
    (( n > 1 )) && above="$(sed -n "$((n - 1))p" "$f")"
    [[ "$text" =~ "// $2: [^[:space:]]" || "$above" =~ "// $2: [^[:space:]]" ]] && continue
    fail "$1" "$f:$n $4 with no '// $2: <reason>'."
  done < <(grep -rnE --include='*.swift' "$3" Pondping PondpingNotificationService)
}

# A publisher's link opens only when the reader taps (I20), and an `http`
# action is sent only after the reader confirms it (I19). A grep can't see a
# tap or a dialog, so the reason says why the call only runs on one: a call
# made on appear, on load or when a push arrives has none to give.
# THREAT-MODEL I19, I20
marked "I19/I20" tap-rule \
  '(ExternalURL\.open|[^.]openURL|NSWorkspace\.shared\.open|UIApplication\.shared\.open|sendHTTPAction)\(' \
  "opens a URL or sends an action"

# Logs keep message content, topics, hashes, URLs and credentials private (G1).
# A value marked `.public`, or written with print, NSLog or os_log's
# %{public}, reaches the system log in the clear, so each says what it is:
# an enumerated outcome, an event kind or a number, never something a server or
# the reader supplied. Logger's default for a string is private, which is
# what an unmarked interpolation gets.
# THREAT-MODEL G1
marked G1 log-rule \
  '(privacy: *\.public|%\{public\}|\b(print|debugPrint|NSLog|dump|os_log)\()' \
  "logs a value in the clear"

if (( failures > 0 )); then
  print -u2 "\n$failures problem(s) with $MODEL. Point each invariant at the code that enforces"
  print -u2 "it now, rewrite the invariant if the rule changed, or fix what broke it (G1, G2, I13, I19, I20, I25)."
  exit 1
fi

if (( UNTESTED )); then
  # Too common to say anything about which rule a test covers.
  stop=" handle fetch decide attempt perform install session stream message hashes target output Models "
  # Every id a test tags, from `// THREAT-MODEL I8, I24` comment lines in the
  # unit and UI tests (a UI test is the only place some rules, like I22, can be
  # seen), and `# THREAT-MODEL G2` in a script that checks the rule itself. A
  # tag must be the whole comment line, so prose that mentions one doesn't count.
  typeset -A tagged
  for line in ${(f)"$(grep -rhE '^[[:space:]]*(//|#) THREAT-MODEL( [IG][0-9]+[a-z]?,?)+[[:space:]]*$' PondpingTests PondpingUITests scripts)"}; do
    line="${line#*THREAT-MODEL }"
    for t in ${=line//,/}; do tagged[$t]=1; done
  done
  untested=()
  for id in ${(on)${(k)ids}}; do
    (( ${+tagged[$id]} )) && continue
    found=0
    for s in ${=symbols[$id]:-}; do
      (( ${#s} < 6 )) && continue
      [[ "$stop" == *" $s "* ]] && continue
      if grep -rqw --include='*.swift' -- "$s" PondpingTests; then found=1; break; fi
    done
    (( found )) || untested+=("$id:${symbols[$id]:-}")
  done
  if (( ${#untested} )); then
    print "No test names these invariants or their symbols:"
    for u in $untested; do print "  ${u%%:*}  (${${u#*:}# })"; done
  else
    print "Every invariant is named by a test, or names a symbol a test uses."
  fi
fi

print "threat model: ok (${#ids} invariants)"
