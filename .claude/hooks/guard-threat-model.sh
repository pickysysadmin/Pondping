#!/bin/zsh
#
# PreToolUse hook: asks Eric before anything changes the threat model's check
# scripts or this guard (#45, CLAUDE.md "When a threat-model check fails, fix
# the code, not the model").
#
# A failing threat-model check is a finding. The cheap way to make it pass is
# to loosen the check, so a change to the checks needs a person to see it. This
# returns "ask" rather than "deny", so Eric can approve a reviewed change.
#
# THREAT-MODEL.md itself isn't guarded since 2026-12-22: Eric lets sessions
# update it and reads what changed in the session's final report.
#
# File tools (Edit, Write, MultiEdit, NotebookEdit) are matched by path. Bash
# is matched by a protected name in a command that can write: an in-place edit,
# a redirect into the file, a move, copy or delete, a git command that rewrites
# the working tree, or a script interpreter. Reading or running the checks
# doesn't ask.
#
set -u

PROTECTED='(scripts/check-threat-model\.sh|scripts/check-network-rules\.sh|\.claude/hooks/guard-threat-model\.sh|\.claude/settings\.json)'
REASON="The threat model's check scripts and their guard change only with Eric's review (CLAUDE.md, #45)."

input="$(cat)"
tool="$(print -r -- "$input" | jq -r '.tool_name // empty')"

ask() {
  jq -n --arg reason "$REASON" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $reason}}'
  exit 0
}

case "$tool" in
  Edit|Write|MultiEdit|NotebookEdit)
    target="$(print -r -- "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')"
    [[ "$target" =~ "(^|/)$PROTECTED\$" ]] && ask
    ;;
  Bash)
    cmd="$(print -r -- "$input" | jq -r '.tool_input.command // empty')"
    [[ "$cmd" =~ "$PROTECTED" ]] || exit 0
    # A redirect into a protected file.
    [[ "$cmd" =~ ">>?[[:space:]]*[^[:space:]]*$PROTECTED" ]] && ask
    # Commands that can write a file named on their line.
    writers='(^|[^[:alnum:]_-])(sed[[:space:]]+(-[a-zA-Z]*[[:space:]]+)*-i|perl[[:space:]]+-[a-zA-Z]*i|tee|mv|cp|rm|ln|truncate|dd|install|patch|ed|ex|python3?|ruby|node|osascript|git[[:space:]]+(checkout|restore|reset|apply|stash|rm|mv|am|cherry-pick|revert|merge|rebase|pull))([[:space:]]|$)'
    [[ "$cmd" =~ "$writers" ]] && ask
    ;;
esac
exit 0
