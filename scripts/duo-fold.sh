#!/bin/zsh
# Sets an iPhone Duo simulator's fold state, or rotates it, by pressing Device Hub's buttons
# (Xcode's Device Hub has no command line for the fold). Only the named simulator is touched.
#   scripts/duo-fold.sh <simulator name> Closed|"Partially Open"|Open|"Rotate Right"
# Needs Accessibility access for the terminal (System Settings > Privacy & Security >
# Accessibility), because it drives Device Hub through System Events. The simulator must be booted.
set -euo pipefail
[[ $# -eq 2 ]] || { print -u2 "usage: $0 <simulator name> Closed|'Partially Open'|Open|'Rotate Right'"; exit 1; }
name=$1
state=$2
case $state in
  Closed|"Partially Open"|Open|"Rotate Right") ;;
  *) print -u2 "unknown state: $state"; exit 1 ;;
esac

open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app
sleep 2
# A loaded Mac starts Device Hub slowly: its process is there before its menu bar and windows
# are, and an early look failed with "Can't get menu bar 1 of process DeviceHub. Invalid index"
# (-1719), which sent the Duo's inner rows to the resizable stand-in (2026-12-09, three lanes).
# The script waits up to 45 s for the menu bar, and the whole press is tried three times.
press() {
# perl's alarm, not timeout(1): macOS 26 has no timeout.
# One Device Hub sequence at a time on this Mac (select the row, check the window, press the
# button): two jobs run at once on each Mac, and one's selection must never land between the
# other's steps. The lock waits up to 5 minutes.
/usr/bin/lockf -k -t 300 /tmp/plain-devicehub.lock perl -e 'alarm 90; exec @ARGV' osascript - "$name" "$state" <<'OSA'
on run argv
  set simName to item 1 of argv
  set foldState to item 2 of argv
  tell application "System Events" to tell process "DeviceHub"
    set ready to false
    repeat 45 times
      try
        get menu bar 1
        set ready to true
        exit repeat
      end try
      delay 1
    end repeat
    if not ready then error "before the press: Device Hub's menu bar never came"
    -- A closed or hidden window comes back from the Window menu: the simulator's own item, or
    -- else the devices window ("Devices (No Selection)" once every window was closed, seen on
    -- this Mac 2026-12-10), whose sidebar then picks the simulator.
    if (count of windows) is 0 then
      set opened to false
      repeat with m in menu items of menu "Window" of menu bar 1
        try
          set itemName to name of m
          set isItem to (itemName is simName)
          if not isItem and itemName starts with simName then
            set isItem to ("abcdefghijklmnopqrstuvwxyz0123456789-_." does not contain (character ((length of simName) + 1) of itemName))
          end if
          if isItem then
            click m
            set opened to true
            exit repeat
          end if
        end try
      end repeat
      if not opened then
        repeat with m in menu items of menu "Window" of menu bar 1
          try
            if (name of m) starts with "Devices" then
              click m
              exit repeat
            end if
          end try
        end repeat
      end if
      repeat 10 times
        if (count of windows) > 0 then exit repeat
        delay 1
      end repeat
    end if
    if (count of windows) is 0 then error "before the press: Device Hub has no window, and its Window menu brought none back"
    set w to window 1
    set sidebar to outline 1 of scroll area 1 of group 1 of splitter group 1 of group 1 of splitter group 1 of group 1 of w
    -- The simulator's own row, by its exact name (never one whose name only starts with it:
    -- "plain-x-duo-inner" and "plain-x-duo-inner-portrait" both exist).
    set selected to false
    repeat with r in rows of sidebar
      try
        if (value of static text 1 of UI element 1 of r) is simName then
          select r
          set selected to true
          exit repeat
        end if
      end try
    end repeat
    if not selected then error "before the press: Device Hub lists no simulator named " & simName
    delay 1.5
    set shown to name of window 1
    set nameEnds to (shown is simName)
    if not nameEnds and shown starts with simName then
      -- The title goes on past the name (" — iPhone Duo"): the name ends where a character no
      -- simulator name has comes next, so "plain-x-duo-inner-portrait" is not "plain-x-duo-inner".
      set nextCharacter to character ((length of simName) + 1) of shown
      set nameEnds to ("abcdefghijklmnopqrstuvwxyz0123456789-_." does not contain nextCharacter)
    end if
    if not nameEnds then error "before the press: Device Hub shows " & shown & ", not " & simName
    set controls to group 3 of splitter group 1 of group 1 of splitter group 1 of group 1 of window 1
    repeat with b in (buttons of controls)
      if (value of attribute "AXHelp" of b) is foldState then
        click b
        return foldState
      end if
    end repeat
    error "before the press: Device Hub has no " & foldState & " button for " & simName
  end tell
end run
OSA
}
# A fold state is the same however often it is pressed, so any failure is tried again. A
# rotation is not: tried again only when it failed before its press (its error says so), never
# after a time-out or an error that may have come after the click (a second turn).
for try in 1 2 3; do
  err=$(mktemp -t duo-fold)
  if press 2>$err; then rm -f $err; exit 0; fi
  cat $err >&2
  if [[ $state == "Rotate Right" ]] && ! grep -q "before the press" $err; then
    rm -f $err
    print -u2 "duo-fold: the rotation failed where it may have turned already: not tried again"
    exit 1
  fi
  rm -f $err
  print -u2 "duo-fold: try $try of 3 failed"
  open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app
  sleep 5
done
exit 1
