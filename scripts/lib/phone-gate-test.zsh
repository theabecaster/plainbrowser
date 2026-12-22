#!/bin/zsh
# Self-test for scripts/lib/phone-gate.zsh without a phone: a pass goes on, a failure stops the
# upload with its reason, a phone away goes on loudly, a check that never answers goes on loudly
# within the wait, and a check that dies without a verdict goes on loudly. scripts/check.sh --lint
# runs it (about 10 s).
set -uo pipefail
source "${0:A:h}/phone-gate.zsh"
T=$(mktemp -d -t phone-gate-test) || exit 2
trap 'rm -rf -- "$T"' EXIT
bad=0
check() { if eval "$2"; then print "  ok   $1"; else print "  FAIL $1"; bad=1; fi; }

run() {  # run <name> <stand-in command>: the gate's answer in $T/<name>.out, its status in $T/<name>.rc
  PLAIN_PHONE_CHECK_CMD=$2 PLAIN_PHONE_GATE_MAX=${3:-20}
  export PLAIN_PHONE_CHECK_CMD PLAIN_PHONE_GATE_MAX
  unset PHONE_GATE_PID
  phone_gate_start $T/$1 test-lane
  phone_gate_wait > $T/$1.out 2>&1
  print $? > $T/$1.rc
  print -r -- "$PHONE_GATE_REASON" > $T/$1.reason
}

run pass 'print -r -- "$2 pass PHONECHECK motion=600" > $1/verdict'
check "a pass goes on" '[[ $(<$T/pass.rc) == 0 ]] && grep -q "phone check: PASS PHONECHECK motion=600" $T/pass.out'

run fail 'print -r -- "$2 fail 1 of 4 failed: PhoneCheckTests/testTheScannerGetsCameraFrames; Plain crashed on the phone (Plain-x.ips, kept)" > $1/verdict; exit 1'
check "a failure stops the upload, with its reason" '[[ $(<$T/fail.rc) == 1 ]] && grep -q "Plain crashed on the phone" $T/fail.reason && grep -q "phone check: FAIL" $T/fail.out'

run nobuild 'print -r -- "$2 fail the check did not build: PassportCardView.swift:12: error: x" > $1/verdict; exit 1'
check "a check that did not build stops the cut, said as a build, not a phone failure" '[[ $(<$T/nobuild.rc) == 1 ]] && grep -q "does not build for the phone" $T/nobuild.out && ! grep -q "FAIL" $T/nobuild.out && [[ $(PHONE_GATE_REASON=$(<$T/nobuild.reason) phone_gate_words) == "the phone check did not build (PassportCardView.swift:12: error: x)" ]]'

run away 'print -r -- "$2 away the test phone does not answer (cable, Wi-Fi or pairing)" > $1/verdict; exit 3'
check "a phone away goes on, loudly" '[[ $(<$T/away.rc) == 0 ]] && grep -q "!!! PHONE CHECK NOT RUN: the test phone does not answer" $T/away.out'

began=$SECONDS
# This run's own stand-in, by a length no other process uses: other lanes' lints run this test
# at the same time, and their `sleep 300` is not ours (a lint failed on one, ci-green-3).
nap=300.$$
run slow "exec sleep $nap" 3
check "a check that never answers goes on, loudly, within the wait" '[[ $(<$T/slow.rc) == 0 ]] && grep -q "no verdict in 3 s" $T/slow.out && (( SECONDS - began < 15 ))'
check "and is ended, with what it started" '! kill -0 $PHONE_GATE_PID 2>/dev/null && ! pgrep -f "sleep $nap" >/dev/null'

run stale "print -r -- \"cut-0-0 pass from another cut\" > \$1/verdict; exec sleep $nap" 3
check "a verdict from another cut is never read" '[[ $(<$T/stale.rc) == 0 ]] && grep -q "no verdict in 3 s" $T/stale.out && ! grep -q "PASS" $T/stale.out'

run dead 'exit 7'
check "a check that dies without a verdict goes on, loudly" '[[ $(<$T/dead.rc) == 0 ]] && grep -q "ended without a verdict (exit 7" $T/dead.out'

print "phone gate: $( (( bad )) && print FAILED || print all passed)"
exit $bad
