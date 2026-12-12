#!/bin/zsh
# Sets an iPhone Duo simulator's fold state, or rotates it, by pressing Device Hub's buttons
# (Xcode's Device Hub has no command line for the fold). Only the named simulator is touched.
#   scripts/duo-fold.sh <simulator name> Closed|"Partially Open"|Open|"Rotate Right"
# Needs Accessibility access for the terminal (System Settings > Privacy & Security >
# Accessibility), because it drives Device Hub through System Events. The simulator must be booted.
set -euo pipefail
source "${0:A:h}/lib/sim.zsh"
[[ $# -eq 2 ]] || { print -u2 "usage: $0 <simulator name> Closed|'Partially Open'|Open|'Rotate Right'"; exit 1; }
name=$1
state=$2
case $state in
  Closed|"Partially Open"|Open|"Rotate Right") ;;
  *) print -u2 "unknown state: $state"; exit 1 ;;
esac

# Device Hub selects by name: refuse if the name is missing, ambiguous, or not booted.
devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
  print -u2 "duo-fold: failed to list simulators"
  exit 1
}
jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
  print -u2 "duo-fold: invalid simulator list"
  exit 1
}
match_info=$(jq -r --arg n "$name" '
  [.devices[][] | select(.name == $n and .isAvailable == true) | (.state // "")]
  | "\(length)\u001f\(.[0] // "")"
' <<<"$devices_json") || {
  print -u2 "duo-fold: failed to parse simulator list"
  exit 1
}
IFS=$'\x1f' read -r match_count match_state <<<"$match_info"
if [[ $match_count != 1 ]]; then
  print -u2 -r -- "duo-fold: $match_count available simulators are named '$name'; refusing"
  exit 1
fi
if [[ $match_state != Booted ]]; then
  print -u2 -r -- "duo-fold: '$name' is not Booted (state: ${match_state:-unknown}); refusing"
  exit 1
fi

open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app
sleep 2
# perl's alarm, not timeout(1): macOS 26 has no timeout. One Device Hub sequence at a time on this
# Mac (select the row, check the window, press the button): two jobs run at once on each Mac, and
# one's selection must never land between the other's steps. The lock waits up to 5 minutes.
/usr/bin/lockf -k -t 300 /tmp/plain-devicehub.lock perl -e 'alarm 60; exec @ARGV' osascript - "$name" "$state" <<'OSA'
on matchesSim(titleText, simName)
  if titleText is missing value then return false
  if titleText is simName then return true
  if titleText starts with (simName & " –") then return true
  if titleText starts with (simName & " —") then return true
  if titleText starts with (simName & " -") then return true
  return false
end matchesSim

on run argv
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
        click b
        return foldState
      end if
    end repeat
    error "Device Hub has no " & foldState & " button for " & simName
  end tell
end run
OSA
