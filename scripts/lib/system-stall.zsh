# The simulator's SpringBoard can lose the end of one of its own animations (seen 2026-12-23, as an
# iPad turned back upright). XCUITest then waits 60 s for it before every step of every later test,
# whatever Plain does: 49 waits in one run (docs/testing.md, "A stuck SpringBoard").
# scripts/test.sh sources this; scripts/lib/system-stall-test.zsh tests it.

# Prints "<count> <test>" for the 60 s waits in <log> that were on SpringBoard: how many, and the test
# the last one was in. A wait on Plain, or on anything else, is never counted: the app waited for is
# the one named by the step right before the timeout, in the same test; any other step forgets it.
system_stalls() {
  LC_ALL=C awk '
    /^Test Case .* started/ { on = ""; test = $3 " " $4; gsub(/[^A-Za-z0-9_. ]/, "", test); sub(/^PlainUITests\./, "", test); sub(/ /, "/", test); next }
    /App animations complete notification not received/ { if (on == "com.apple.springboard") { n++; last = test }; on = ""; next }
    /^ *t = .*Wait for [^ ]+ to idle/ { on = $0; sub(/.*Wait for /, "", on); sub(/ to idle.*/, "", on); next }
    /^ *t = / { on = "" }
    END { print n + 0, last }' "$1"
}

_springboard_pid() {
  with_timeout 30 xcrun simctl spawn "$1" launchctl list 2>/dev/null | awk '$3 == "com.apple.SpringBoard" { print $1 }'
}

# Restarts <udid>'s SpringBoard and waits for the new one. The test in progress ends with it, as at
# a test's time limit; xcodebuild goes on with the next.
restart_springboard() {
  local was now
  was=$(_springboard_pid "$1") || true
  with_timeout 30 xcrun simctl spawn "$1" launchctl stop com.apple.SpringBoard 2>/dev/null || true
  for _ in {1..20}; do
    now=$(_springboard_pid "$1") || true
    [[ $now == <-> && $now != "$was" ]] && return 0
    sleep 1
  done
  return 1
}

# Follows <log> while the file <flag> and this shell's process exist, and restarts <udid>'s
# SpringBoard at each new wait on it. Says so each time through `note`. To end it, remove <flag> and
# wait for it: a restart under way is finished, and a wait written last is still named.
system_stall_watch() {
  trap - EXIT INT TERM HUP
  local udid=$1 log=$2 label=$3 flag=$4 seen=0 count name running=1
  while (( running )); do
    sleep ${PLAIN_STALL_POLL:-1}
    kill -0 $$ 2>/dev/null || return 0
    [[ -e $flag ]] || running=0
    [[ -f $log ]] || continue
    read -r count name <<<"$(system_stalls "$log")"
    (( count > seen )) || continue
    local what="SPRINGBOARD STUCK $label: a 60 s wait on the simulator's SpringBoard, not on Plain, in $name"
    if (( ! running )); then
      note "$what, as the run ended"
    elif restart_springboard "$udid"; then
      note "$what; restarted it, the run goes on"
    else
      note "$what; it could not be restarted"
    fi
    # Waits written while it restarted were on the old one.
    read -r seen name <<<"$(system_stalls "$log")"
  done
}
