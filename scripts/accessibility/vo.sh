#!/bin/zsh
# Steps VoiceOver through Pondping and prints what it says after each step
# (#22). Needs "Allow VoiceOver to be controlled with AppleScript" on in
# VoiceOver Utility, and VoiceOver running.
#
#   scripts/accessibility/vo.sh activate right right in down down press
#
# Steps: activate (bring Pondping forward), right, left, up, down,
# in (interact), out (stop interacting), press (VO-Space).
for c in "$@"; do
  case $c in
    activate) osascript -e 'tell application "System Events" to set frontmost of (first process whose name is "Pondping") to true' ;;
    right|left|up|down) osascript -e "tell application \"VoiceOver\" to tell vo cursor to move $c" ;;
    in) osascript -e 'tell application "VoiceOver" to tell vo cursor to move into item' ;;
    out) osascript -e 'tell application "VoiceOver" to tell vo cursor to move out of item' ;;
    press) osascript -e 'tell application "VoiceOver" to tell vo cursor to perform action' ;;
  esac
  sleep 0.8
  print -r -- "$c → $(osascript -e 'tell application "VoiceOver" to get content of last phrase' 2>&1 | tr '\n' ' ' | cut -c1-200)"
done
