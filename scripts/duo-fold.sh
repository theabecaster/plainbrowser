#!/bin/zsh
# Sets an iPhone Duo simulator's fold state, or rotates it, by pressing Device Hub's buttons
# (Xcode's Device Hub has no command line for the fold). Only the named simulator is touched.
#   scripts/duo-fold.sh <simulator name> Closed|"Partially Open"|Open|"Rotate Right"
#   scripts/duo-fold.sh --probe     can this Mac drive Device Hub? Exit 0 yes, 3 no (and why).
# Needs Accessibility access for the terminal (System Settings > Privacy & Security >
# Accessibility), because it drives Device Hub through System Events. The simulator must be booted.
# Exit codes: 0 pressed, 3 failed before pressing any button, 1 click may have happened.
#
# The fold buttons sit in the device's action bar (help text Closed, Partially Open, Open, Rotate
# Right). Until the canvas is up after a boot, the same spot holds the device's header, whose
# button has no help text: reading it failed the whole press with -1728 "Can't get attribute
# AXHelp" (2026-12-12 and 12-17). So every label is read on its own, the button is waited for (up
# to 20 s), then looked for in the whole window by a bounded walk, and a run that finds none lists
# the labels it saw. The sidebar row is found by the simulator's id.
# `open -a` on a running Device Hub failed with -1712 (an Apple event timeout) on 2026-12-17: it
# opens Device Hub only when it is not running. --probe tells, in 30 s, whether this Mac's
# Device Hub answers System Events, before a matrix builds anything.
set -euo pipefail
source "${0:A:h}/lib/sim.zsh"
HUB=/Applications/Xcode.app/Contents/Applications/DeviceHub.app

locked() { ioreg -n Root -d1 2>/dev/null | grep -q '"CGSSessionScreenIsLocked"=Yes'; }

# Device Hub running, without `open` when it already is: `open -a` asks the running app through
# LaunchServices and failed with -1712 while Device Hub was busy.
hub_up() {
  pgrep -x DeviceHub >/dev/null && return 0
  with_timeout 60 open -g -a $HUB || return 1
  sleep 2
}

if [[ ${1:-} == --probe ]]; then
  [[ -d $HUB ]] || { print -u2 "duo-fold: no Device Hub on this Mac ($HUB)"; exit 3; }
  locked && { print -u2 "duo-fold: screen is locked"; exit 3; }
  hub_up || { print -u2 "duo-fold: Device Hub does not open"; exit 3; }
  out=$(perl -e 'alarm 30; exec @ARGV or exit 71' osascript -e \
    'tell application "System Events" to tell process "DeviceHub" to return count of windows' 2>&1) || {
    print -u2 -r -- "duo-fold: Device Hub cannot be driven on this Mac (System Events: ${out:-no answer in 30 s})"
    exit 3
  }
  print "duo-fold: Device Hub answers ($out windows)"
  exit 0
fi

[[ $# -eq 2 ]] || { print -u2 "usage: $0 <simulator name> Closed|'Partially Open'|Open|'Rotate Right' | --probe"; exit 3; }
name=$1
state=$2
case $state in
  Closed|"Partially Open"|Open|"Rotate Right") ;;
  *) print -u2 "unknown state: $state"; exit 3 ;;
esac

# Device Hub drives booted devices only: refuse unless exactly one booted available simulator has
# this exact name. Its id finds its row in Device Hub's sidebar.
devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
  print -u2 "duo-fold: failed to list simulators"
  exit 3
}
jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
  print -u2 "duo-fold: invalid simulator list"
  exit 3
}
match=$(jq -r --arg n "$name" '
  [.devices[][] | select(.name == $n and .isAvailable == true and .state == "Booted")]
  | "\(length) \(.[0].udid // "")"
' <<<"$devices_json") || {
  print -u2 "duo-fold: failed to parse simulator list"
  exit 3
}
match_count=${match%% *}
udid=${match#* }
if [[ $match_count != 1 ]]; then
  print -u2 -r -- "duo-fold: $match_count booted simulators are named '$name'; refusing"
  exit 3
fi

if locked; then
  print -u2 "duo-fold: screen is locked"
  exit 3
fi

hub_up || {
  print -u2 "duo-fold: failed to open Device Hub"
  exit 3
}
errfile=$(mktemp "${TMPDIR:-/tmp}/plain-duo-fold.XXXXXX") || {
  print -u2 "duo-fold: failed to create temp file"
  exit 3
}
trap 'rm -f -- "$errfile"' EXIT
# perl's alarm, not timeout(1): macOS 26 has no timeout. One Device Hub sequence at a time on this
# Mac (select the row, check the window, press the button): two jobs run at once on each Mac, and
# one's selection must never land between the other's steps. The lock waits up to 5 minutes.
rc=0
/usr/bin/lockf -k -t 300 /tmp/plain-devicehub.lock perl -e 'alarm 90; exec @ARGV or exit 71' osascript - "$name" "$state" "$udid" 2>"$errfile" <<'OSA' || rc=$?
on matchesSim(titleText, simName)
  if titleText is missing value then return false
  if titleText is simName then return true
  if titleText starts with (simName & " –") then return true
  if titleText starts with (simName & " —") then return true
  if titleText starts with (simName & " -") then return true
  return false
end matchesSim

-- One attribute as text, or "" when the element does not have it (never an error).
on attr(e, attrName)
  tell application "System Events"
    try
      set v to value of attribute attrName of e
      if v is missing value then return ""
      return v as text
    on error
      return ""
    end try
  end tell
end attr

-- The button whose label is the state, among <els>: help first (what Device Hub's action bar
-- carries: Home, Rotate Right, Closed, Partially Open, Open), then description, then title.
on pickLabeled(els, wanted)
  repeat with attrName in {"AXHelp", "AXDescription", "AXTitle"}
    repeat with e in els
      if my attr(e, attrName) is wanted then return contents of e
    end repeat
  end repeat
  return missing value
end pickLabeled

-- The device's action bar: group 3 of the content split view (Device Hub 27.2 and 27.3). Its
-- buttons, or {} while the canvas is not up (the group is then the device's header).
on barButtons(w)
  tell application "System Events"
    try
      return buttons of group 3 of splitter group 1 of group 1 of splitter group 1 of group 1 of w
    on error
      return {}
    end try
  end tell
end barButtons

-- Every button in the window, found by a walk that never enters the sidebar or a group of more
-- than 30 children (the phone's screens: their accessibility trees made `entire contents` run
-- past 150 s once the Duo was booted, 2026-12-17).
on walkButtons(e, depth)
  set found to {}
  tell application "System Events"
    try
      set kids to UI elements of e
    on error
      return {}
    end try
    repeat with k in kids
      set r to ""
      try
        set r to role of k
      end try
      if r is in {"AXButton", "AXRadioButton", "AXCheckBox"} then set end of found to contents of k
      if depth < 9 and r is not "AXOutline" then
        set n to 0
        try
          set n to count of UI elements of k
        end try
        if n > 0 and n <= 30 then set found to found & my walkButtons(contents of k, depth + 1)
      end if
    end repeat
  end tell
  return found
end walkButtons

on labelList(els)
  set out to {}
  repeat with e in els
    set t to my attr(e, "AXHelp")
    if t is "" then set t to my attr(e, "AXDescription")
    if t is "" then set t to my attr(e, "AXTitle")
    if t is not "" then set end of out to t
  end repeat
  set AppleScript's text item delimiters to ", "
  set s to out as text
  set AppleScript's text item delimiters to ""
  return s
end labelList

on run argv
  set clicked to false
  try
    set simName to item 1 of argv
    set foldState to item 2 of argv
    set simID to item 3 of argv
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
      if (count of windows) is 0 then error "Device Hub has no window"
      -- The simulator's sidebar row, by its id (its texts carry "TableRow.Device.<id>"), selected
      -- even when the window's title already matches. By name only when no row carries an id
      -- at all (an older Device Hub); a named row whose id differs is never taken.
      set target to missing value
      set byName to missing value
      set anyID to false
      repeat with r in (rows of (outline 1 of scroll area 1 of group 1 of splitter group 1 of group 1 of splitter group 1 of group 1 of window 1))
        try
          set t to static text 1 of UI element 1 of r
          set rowID to my attr(t, "AXIdentifier")
          if rowID starts with "TableRow.Device." then set anyID to true
          if rowID ends with simID then
            set target to contents of r
            exit repeat
          end if
          if (value of t) is simName and rowID is "" and byName is missing value then set byName to contents of r
        end try
      end repeat
      if target is missing value and not anyID then set target to byName
      if target is missing value then error "Device Hub's sidebar has no row for " & simName & " (" & simID & ")"
      -- Some Macs answer `selected` with no value (macOS 27.2, 2026-12-22): then select anyway.
      set isSelected to false
      try
        if (selected of target) is true then set isSelected to true
      end try
      if not isSelected then
        select target
        delay 1.5
      end if
      if not (my matchesSim(name of window 1, simName)) then error "Device Hub shows " & (name of window 1) & ", not " & simName
      -- The action bar comes up a few seconds after a boot: wait for the button, up to 20 s;
      -- then look through the whole window once, in case the bar moved.
      set b to missing value
      repeat 10 times
        set b to my pickLabeled(my barButtons(window 1), foldState)
        if b is not missing value then exit repeat
        delay 2
      end repeat
      -- The fallback takes only Device Hub's own action-bar controls (identifier
      -- "...actionbar.control..."), never a button of the app on the phone's screen.
      set seen to {}
      if b is missing value then
        set seen to my walkButtons(window 1, 0)
        set barOnly to {}
        repeat with e in seen
          if my attr(e, "AXIdentifier") contains ".actionbar.control." then set end of barOnly to contents of e
        end repeat
        set b to my pickLabeled(barOnly, foldState)
      end if
      -- The waits above leave time for the window to change device: check it again before a press.
      -- A row that answers "not selected" stops it; one that gives no value (as above) does not,
      -- because it was selected above and the window's title names the device.
      set movedOff to false
      try
        if (selected of target) is false then set movedOff to true
      end try
      if movedOff or not (my matchesSim(name of window 1, simName)) then error "Device Hub moved off " & simName & " before the press"
      if b is missing value and foldState is "Rotate Right" then
        -- Controls > Rotate Right acts on the device of the front window (the one checked above).
        set clicked to true
        click menu item "Rotate Right" of menu 1 of menu bar item "Controls" of menu bar 1
        return foldState
      end if
      if b is missing value then error "Device Hub has no " & foldState & " button for " & simName & " (buttons seen: " & my labelList(seen) & ")"
      set clicked to true
      click b
      return foldState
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
(( rc == 142 )) && print -u2 "duo-fold: Device Hub did not finish the $state press in 90 s; stopped (it may have pressed)"
if (( rc == 0 )); then
  exit 0
fi
if (( rc >= 64 && rc <= 78 )) || grep -qF "duo-fold-preclick:" "$errfile" 2>/dev/null; then
  exit 3
fi
exit 1
