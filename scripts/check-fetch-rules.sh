#!/bin/zsh
#
# Fails when app code fetches from the store with nothing to bound how many
# rows it loads (#117, docs/notes/75-paged-fetches.md). A server decides how
# many rows there are, so a fetch without a limit is work a server can grow.
#
# It's a grep, not a parser, on purpose, like check-network-rules.sh: no
# dependencies, well under a second, and `scripts/run-tests.sh` calls it before
# every unit run. Each `FetchDescriptor` needs one of these:
#
#   - `<name>.fetchLimit = ` on its variable, before the function ends;
#   - `ModelContext.forEachPage` instead, which pages (PagedFetch.swift);
#   - `fetchCount(` around it, on its line or the one above. SQLite counts
#     without loading a row: 50,000 take a few milliseconds;
#   - a reason, on its line or the one above:
#
#         // fetch-rule: <why it's bounded>
#
# A reason says what holds, so one that says "normally" or "usually" fails,
# wherever it is (#124). "Normally one row each" was one a server didn't keep to.
#
# `@Query`, `fetchIdentifiers(` and a context's `enumerate(` load rows without
# showing a limit, so they need a reason too. `delete(model:where:)` loads
# none, so it isn't checked.
#
# What a grep can't see: whether the limit is a sensible one, or is set only on
# some paths. Comment lines and test targets aren't checked.
#
# Usage: scripts/check-fetch-rules.sh [folder ...]   (default: the app's code)
#
# THREAT-MODEL G6
set -u
cd "$(dirname "$0")/.."

DIRS=("$@")
(( ${#DIRS} )) || DIRS=(Pondping PondpingNotificationService)

find "${DIRS[@]}" -name '*.swift' -print0 | xargs -0 awk '
  function check(   i, j, name, bounded, limit) {
    # A reason, with any comment lines it runs on to.
    for (i = 1; i <= n; i++) {
      if (line[i] !~ /\/\/ fetch-rule:/) continue
      for (j = i; j <= n && (j == i || line[j] ~ /^[[:space:]]*\/\//); j++) {
        if (tolower(line[j]) !~ /(^|[^a-z])(normally|usually)([^a-z]|$)/) continue
        print file ":" j ": a reason has to hold every time, not \"normally\" or \"usually\""
        failures++
      }
    }
    for (i = 1; i <= n; i++) {
      if (line[i] ~ /^[[:space:]]*\/\//) continue
      if (line[i] !~ /FetchDescriptor|@Query|\.fetchIdentifiers\(|[cC]ontext\.enumerate\(/) continue
      # A return type. The descriptor itself is made, and checked, inside.
      if (line[i] ~ /-> *FetchDescriptor[^(]*\{ *$/) continue
      if ((line[i] ~ /\/\/ fetch-rule: [^[:space:]]/) || (line[i - 1] ~ /\/\/ fetch-rule: [^[:space:]]/)) continue
      if (line[i] ~ /fetchCount\(.*FetchDescriptor/ || line[i - 1] ~ /fetchCount\( *$/) continue
      bounded = 0
      if (match(line[i], /var [A-Za-z_][A-Za-z0-9_]*(: *FetchDescriptor(<[A-Za-z]+>)?)? *= *(FetchDescriptor|\.init)/)) {
        name = substr(line[i], RSTART + 4)
        sub(/[^A-Za-z0-9_].*/, "", name)
        limit = "^[[:space:]]*" name "\\.fetchLimit = "
        # To the brace that closes the member, or the type.
        for (j = i + 1; j <= n && line[j] !~ /^(    )?\}/; j++) if (line[j] ~ limit) { bounded = 1; break }
      }
      if (bounded) continue
      text = line[i]; sub(/^[[:space:]]+/, "", text)
      print file ":" i ": a fetch with nothing to bound it:\n    " text
      failures++
    }
  }
  FNR == 1 { check(); n = 0; file = FILENAME; delete line }
  { line[FNR] = $0; n = FNR }
  END {
    check()
    if (!failures) exit 0
    print "\n" failures " problem(s): a fetch a server could grow (docs/notes/75-paged-fetches.md). Set a fetchLimit, use"
    print "ModelContext.forEachPage, or say what bounds it: // fetch-rule: <why>"
    exit 1
  }
' >&2 || exit 1
print "fetch rules: ok"
