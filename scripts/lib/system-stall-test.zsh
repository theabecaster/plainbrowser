#!/bin/zsh
# Self-test for scripts/lib/system-stall.zsh: a 60 s wait on SpringBoard is counted and restarts it
# once; a wait on Plain or on another app is not and restarts nothing. No simulator is used.
# scripts/check.sh --lint runs it.
set -euo pipefail
source "${0:A:h}/system-stall.zsh"
dir=$(mktemp -d); trap 'rm -rf $dir' EXIT
fail() { print -u2 "system-stall-test: $*"; exit 1; }
wait_on() {
  print "Test Case '-[PlainUITests.$2 $3]' started."
  print "    t =     3.87s     Wait for dev.abrahamgonzalez.plainbrowser to idle"
  [[ $1 == plain ]] || print "    t =     3.96s         Wait for com.apple.$1 to idle"
  print "    t =    63.99s App animations complete notification not received, will attempt to continue."
  print "    t =    64.54s     Wait for dev.abrahamgonzalez.plainbrowser to idle"
}
{ wait_on plain A testPlain; wait_on Preferences B testOther; } >$dir/plain.log
[[ $(system_stalls $dir/plain.log) == "0 " ]] || fail "a wait on Plain was counted: $(system_stalls $dir/plain.log)"
# The wait on SpringBoard ended; the timeout that comes later, after another step, is not its own.
{ print "    t = 1.00s Wait for com.apple.springboard to idle"; print "    t = 1.10s Synthesize event"
  print "    t = 62.00s App animations complete notification not received, will attempt to continue."; } >$dir/later.log
[[ $(system_stalls $dir/later.log) == "0 " ]] || fail "a timeout after another step was counted"
{ cat $dir/plain.log; wait_on springboard C testStuck; } >$dir/both.log
[[ $(system_stalls $dir/both.log) == "1 C/testStuck" ]] || fail "read $(system_stalls $dir/both.log)"

restart_springboard() { print "$1" >>$dir/restarts; }
note() { print -r -- "$*" >>$dir/notes; }
: >$dir/restarts; : >$dir/notes
cp $dir/plain.log $dir/run.log
: >$dir/flag
PLAIN_STALL_POLL=0.1 system_stall_watch SIM $dir/run.log "UI" $dir/flag & watcher=$!
sleep 1
[[ ! -s $dir/restarts ]] || fail "a wait on Plain restarted SpringBoard"
wait_on springboard C testStuck >>$dir/run.log
for _ in {1..50}; do [[ -s $dir/notes ]] && break; sleep 0.1; done
sleep 0.5
rm $dir/flag; wait $watcher || fail "the watch failed"
[[ $(<$dir/restarts) == SIM ]] || fail "one wait on SpringBoard restarts it once, got: $(<$dir/restarts)"
grep -q "in C/testStuck; restarted" $dir/notes || fail "the summary does not name the test: $(<$dir/notes)"
print "system-stall-test: ok"
