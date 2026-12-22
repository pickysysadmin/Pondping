#!/bin/zsh
#
# Fails when app code reads from the network, or converts a number, in a way
# that skips the hostile-server rule (#54, docs/notes/33-hostile-servers.md).
#
# It's a grep, not a parser, on purpose: no dependencies, it runs in well under
# a second, and `scripts/run-tests.sh` calls it before every unit run. It looks
# for the calls that bypass the shared helpers:
#
#   - URLSession reads: `.data(for:` / `.data(from:`, `.bytes(for:` /
#     `.bytes(from:`, `.download(for:` / `.download(from:`, `.upload(for:`,
#     `dataTask(`, `downloadTask(`, `uploadTask(`, `webSocketTask(`,
#     `streamTask(`. Use `URLSession.boundedData` instead.
#   - `Data(contentsOf:` and `String(contentsOf:`, which read a remote URL
#     with no limit just as happily as a local file.
#   - `.seconds(` / `.milliseconds(` given anything but a number literal:
#     `Duration`'s floating-point initializers trap on NaN and out of range.
#   - A session from anywhere but `URLSession.keepingNothing` (#97):
#     `URLSession.shared`, a `.shared` default, or `URLSession(` itself. They
#     keep cookies, a cache or credentials between requests.
#
# It also checks that the notification extension invalidates its session after
# each push (#97), which no unit test can reach.
#
# A line that has a reason to do one of these carries a marker on the same
# line or the line above it:
#
#     // network-rule: <why it's safe>
#
# The reason is required. Comment lines and test targets aren't checked.
#
# THREAT-MODEL G4
set -u
cd "$(dirname "$0")/.."

DIRS=(Pondping PondpingNotificationService)

PATTERN='\.(data|bytes|download|upload)\((for|from):|(dataTask|downloadTask|uploadTask|webSocketTask|streamTask)\(|\b(Data|String)\(contentsOf:|\.(seconds|milliseconds)\([^0-9)]|\bURLSession(\(|\.shared\b|\.init\()|(session:|URLSession =) *\.(shared\b|init\()'

failures=0
NSE=PondpingNotificationService/NotificationService.swift
if ! grep -qF 'defer { session.finishTasksAndInvalidate() }' "$NSE"; then
  print -u2 "$NSE: the push's session is never invalidated (#97)."
  failures=$((failures + 1))
fi
while IFS= read -r hit; do
  file="${hit%%:*}"
  rest="${hit#*:}"
  line="${rest%%:*}"
  text="${rest#*:}"
  # A comment that only mentions the API.
  [[ "$text" =~ '^[[:space:]]*//' ]] && continue
  # A marker with a reason, on this line or the one above.
  above=""
  (( line > 1 )) && above="$(sed -n "$((line - 1))p" "$file")"
  if [[ "$text" =~ '// network-rule: [^[:space:]]' || "$above" =~ '// network-rule: [^[:space:]]' ]]; then
    continue
  fi
  print -u2 "$file:$line: unchecked network read, session or number conversion:"
  print -u2 "    ${text##[[:space:]]#}"
  failures=$((failures + 1))
done < <(grep -rnE --include='*.swift' "$PATTERN" "${DIRS[@]}")

if (( failures > 0 )); then
  print -u2 "\n$failures line(s) break the hostile-server rule (docs/notes/33-hostile-servers.md)."
  print -u2 "Use URLSession.boundedData, URLSession.keepingNothing or a checked conversion (NetworkNumbers.swift),"
  print -u2 "or add '// network-rule: <why it's safe>' on or above the line."
  exit 1
fi
print "network rules: ok"
