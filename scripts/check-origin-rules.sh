#!/bin/zsh
#
# Fails when app code reads a port, or compares a host, outside `WebOrigin`
# (#121, docs/notes/78-web-origin.md). Each audit found one more spelling that
# one of three separate comparisons missed, because `URL`'s parts are nil both
# when they're absent and when they can't be read.
#
# It's a grep, not a parser, on purpose, like check-network-rules.sh: no
# dependencies, well under a second, and `scripts/run-tests.sh` calls it before
# every unit run. Outside Pondping/Networking/WebOrigin.swift it looks for:
#
#   - `.port`, `.host`, `.host(`, `.encodedHost`, `.percentEncodedHost`,
#     `.rangeOfPort` and `.rangeOfHost`. Use `WebOrigin(url)`, or
#     `URL.shownDestination` to show where a link goes;
#   - `==` or `!=` beside something named host, or beside a shown origin, and
#     `hasPrefix`, `hasSuffix` or `contains` on a host. Use
#     `WebOrigin.isSame(as:)`;
#   - `.shownHost`, a spelling #122 removed, which left out the scheme and the
#     port.
#
# A line with a reason to do one of these says so, on it or on the line above:
#
#     // origin-rule: <why it decides nothing>
#
# `section.host`, `topic.host` and the two "Remove <host>" titles are a
# server's name in a list, so they need no reason, except in a comparison.
#
# What a grep can't see: a host kept under another name. Comment lines and test
# targets aren't checked.
#
# Usage: scripts/check-origin-rules.sh [folder ...]   (default: the app's code)
#
# THREAT-MODEL I15a, G5
set -u
cd "$(dirname "$0")/.."

DIRS=("$@")
(( ${#DIRS} )) || DIRS=(Pondping PondpingNotificationService)

find "${DIRS[@]}" -name '*.swift' ! -path 'Pondping/Networking/WebOrigin.swift' -print0 | xargs -0 awk '
  FNR == 1 { above = "" }
  {
    line = $0
    marked = (line ~ /\/\/ origin-rule: [^[:space:]]/) || (above ~ /^[[:space:]]*\/\/ origin-rule: [^[:space:]]/)
    above = line
    if (marked || line ~ /^[[:space:]]*\/\//) next
    compared = line ~ /([hH]ost|[hH]ost\(\)|shown|shownAddress|shownDestination|originString)[?!]? *(==|!=)/ \
      || line ~ /(==|!=) *[A-Za-z_.?!$0-9]*([hH]ost|\.shown|\.shownAddress|shownDestination|originString)([^A-Za-z0-9_]|$)/ \
      || line ~ /[hH]ost(\(\))?[?!]?\.(hasPrefix|hasSuffix|contains|caseInsensitiveCompare)\(/
    rest = line
    gsub(/(section|topic)\.host/, "", rest)
    gsub(/"Remove \\\(\$0\.host\)/, "", rest)
    gsub(/Self\.host\(/, "", rest)
    read_ = rest ~ /\.(port|host|encodedHost|percentEncodedHost|rangeOfPort|rangeOfHost|shownHost)([^A-Za-z0-9_]|$)/
    if (!compared && !read_) next
    sub(/^[[:space:]]+/, "", line)
    print FILENAME ":" FNR ": a host or port read or compared outside WebOrigin:\n    " line
    failures++
  }
  END {
    if (!failures) exit 0
    print "\n" failures " line(s) that work out an origin by themselves (docs/notes/78-web-origin.md). Use WebOrigin, or say"
    print "why it decides nothing: // origin-rule: <why>"
    exit 1
  }
' >&2 || exit 1
print "origin rules: ok"
