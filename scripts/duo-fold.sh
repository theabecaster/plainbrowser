#!/bin/zsh
# Sets an iPhone Duo simulator's fold state, or rotates it, by pressing Device Hub's buttons
# (Xcode's Device Hub has no command line for the fold). Only the named simulator is touched.
#   scripts/duo-fold.sh <simulator name> Closed|"Partially Open"|Open|"Rotate Right"
# Needs Accessibility access for the terminal (System Settings > Privacy & Security >
# Accessibility), because it drives Device Hub through System Events. The simulator must be booted.
# Exit codes: 0 pressed, 3 failed before pressing any button, 1 click may have happened.
set -euo pipefail
source "${0:A:h}/lib/sim.zsh"
[[ $# -eq 2 ]] || { print -u2 "usage: $0 <simulator name> Closed|'Partially Open'|Open|'Rotate Right'"; exit 3; }
name=$1
state=$2
case $state in
  Closed|"Partially Open"|Open|"Rotate Right") ;;
  *) print -u2 "unknown state: $state"; exit 3 ;;
esac

# Device Hub drives booted devices only and selects by name: refuse unless exactly one booted
# available simulator has this exact name.
devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
  print -u2 "duo-fold: failed to list simulators"
  exit 3
}
jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
  print -u2 "duo-fold: invalid simulator list"
  exit 3
}
match_count=$(jq -r --arg n "$name" '
  [.devices[][] | select(.name == $n and .isAvailable == true and .state == "Booted")] | length
' <<<"$devices_json") || {
  print -u2 "duo-fold: failed to parse simulator list"
  exit 3
}
if [[ $match_count != 1 ]]; then
  print -u2 -r -- "duo-fold: $match_count booted simulators are named '$name'; refusing"
  exit 3
fi

if ioreg -n Root -d1 2>/dev/null | grep -q '"CGSSessionScreenIsLocked"=Yes'; then
  print -u2 "duo-fold: screen is locked"
  exit 3
fi

open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app || {
  print -u2 "duo-fold: failed to open Device Hub"
  exit 3
}
sleep 2
errfile=$(mktemp "${TMPDIR:-/tmp}/plain-duo-fold.XXXXXX") || {
  print -u2 "duo-fold: failed to create temp file"
  exit 3
}
trap 'rm -f -- "$errfile"' EXIT
# perl's alarm, not timeout(1): macOS 26 has no timeout. One Device Hub sequence at a time on this
# Mac (select the row, check the window, press the button): two jobs run at once on each Mac, and
# one's selection must never land between the other's steps. The lock waits up to 5 minutes.
rc=0
/usr/bin/lockf -k -t 300 /tmp/plain-devicehub.lock perl -e 'alarm 60; exec @ARGV or exit 71' osascript - "$name" "$state" 2>"$errfile" <<'OSA' || rc=$?
on matchesSim(titleText, simName)
  if titleText is missing value then return false
  if titleText is simName then return true
  if titleText starts with (simName & " –") then return true
  if titleText starts with (simName & " —") then return true
  if titleText starts with (simName & " -") then return true
  return false
end matchesSim

on run argv
  set clicked to false
  try
    set simName to item 1 of argv
    set foldState to item 2 of argv
    tell application "System Events" to tell process "DeviceHub"
      -- A closed or hidden window comes back from the Window menu.
      if (count of windows) is 0 then
        repeat with m in menu items of menu "Window" of menu bar 1
          try
            if my matchesSim(name of m, simName) then
              click m
              exit repeat
            end if
          end try
        end repeat
        delay 1.5
      end if
      set w to window 1
      set sidebar to outline 1 of scroll area 1 of group 1 of splitter group 1 of group 1 of splitter group 1 of group 1 of w
      repeat with r in rows of sidebar
        try
          if (value of static text 1 of UI element 1 of r) is simName then select r
        end try
      end repeat
      delay 1.5
      if not (my matchesSim(name of window 1, simName)) then error "Device Hub shows " & (name of window 1) & ", not " & simName
      set controls to group 3 of splitter group 1 of group 1 of splitter group 1 of group 1 of window 1
      repeat with b in (buttons of controls)
        if (value of attribute "AXHelp" of b) is foldState then
          set clicked to true
          click b
          return foldState
        end if
      end repeat
      error "Device Hub has no " & foldState & " button for " & simName
    end tell
  on error errMsg number errNum
    if not clicked then
      if errNum is -128 then
        error "duo-fold-preclick: " & errMsg
      else
        error "duo-fold-preclick: " & errMsg number errNum
      end if
    end if
    error errMsg number errNum
  end try
end run
OSA
if [[ -s $errfile ]]; then
  cat -- "$errfile" >&2
fi
if (( rc == 0 )); then
  exit 0
fi
if (( rc >= 64 && rc <= 78 )) || grep -qF "duo-fold-preclick:" "$errfile" 2>/dev/null; then
  exit 3
fi
exit 1
