# The phone check as a TestFlight cut runs it (scripts/testflight.sh; docs/testing.md, "The phone
# check"): started beside the archive, waited for before the upload, at most PLAIN_PHONE_GATE_MAX
# seconds (default 600) from its start.
#   pass                      -> go on
#   fail (a crash, a check)   -> stop the upload, with the reason; the phone's reports stay in the out dir
#   away (no phone, locked, not paired) or no verdict in time -> said loudly, and go on: a cut
#                                never hangs on the cable
# Each cut has a token: a verdict from another run (a late one) is never read. The check runs in a
# process group of its own, so ending it ends everything it started (the queue's client and its job).
# The queue may run the check on a test Mac (PLAIN_PHONE_HOST): the check writes to the folder the
# queue gives it in PLAIN_REMOTE_OUT, and the queue brings that home, the verdict first.
# PLAIN_PHONE_CHECK_CMD stands in for the queue command (the self-test, scripts/lib/phone-gate-test.zsh):
# it gets the out dir and the token as $1 and $2.

# phone_gate_start <out-dir> <lane>: starts it in the background, once per cut.
phone_gate_start() {
  [[ -n ${PHONE_GATE_PID:-} ]] && return 0
  PHONE_GATE_OUT=$1
  local lane=$2
  mkdir -p $PHONE_GATE_OUT
  rm -f $PHONE_GATE_OUT/verdict $PHONE_GATE_OUT/restore
  PHONE_GATE_LOG=$PHONE_GATE_OUT/phone-check.log
  PHONE_GATE_TOKEN=cut-$$-$RANDOM$RANDOM
  PHONE_GATE_BEGAN=$SECONDS
  PHONE_GATE_DONE=0
  # Its own process group (setpgrp): ending the group ends all it started.
  local group=(perl -e 'setpgrp(0, 0); exec @ARGV')
  if [[ -n ${PLAIN_PHONE_CHECK_CMD:-} ]]; then
    $group zsh -c "$PLAIN_PHONE_CHECK_CMD" phone-gate "$PHONE_GATE_OUT" "$PHONE_GATE_TOKEN" > $PHONE_GATE_LOG 2>&1 &
  else
    # PLAIN_NO_XCODEGEN reaches a job on this Mac only, where an archive builds from the same project;
    # on a test Mac the lane's project may be an old one.
    PLAIN_PRIORITY=1 PLAIN_NO_XCODEGEN=1 PLAIN_REMOTE_OUT=$PHONE_GATE_OUT $group zsh $HOME/.claude/scripts/plain-remote.zsh device "$lane" \
      "scripts/phone-check.sh --out \"\$PLAIN_REMOTE_OUT\" --token $PHONE_GATE_TOKEN" > $PHONE_GATE_LOG 2>&1 &
  fi
  PHONE_GATE_PID=$!
}

# The verdict of this cut's run, without its token, or nothing.
phone_gate_verdict() {
  local line=""
  [[ -s $PHONE_GATE_OUT/verdict ]] && line=$(<$PHONE_GATE_OUT/verdict)
  [[ $line == "$PHONE_GATE_TOKEN "* ]] && print -r -- "${line#$PHONE_GATE_TOKEN }"
}

# phone_gate_stop: ends a check that has not answered (the cut died or was stopped). One that has
# answered is left to put the normal Plain Dev back.
phone_gate_stop() {
  [[ -n ${PHONE_GATE_PID:-} ]] || return 0
  [[ -n $(phone_gate_verdict) ]] && return 0
  kill -TERM -- -$PHONE_GATE_PID 2>/dev/null || kill -TERM $PHONE_GATE_PID 2>/dev/null
  return 0
}

# phone_gate_wait: 0 go on, 1 stop. Prints what it found; PHONE_GATE_REASON holds a stop's reason.
phone_gate_wait() {
  local max=${PLAIN_PHONE_GATE_MAX:-600} v="" rc
  PHONE_GATE_REASON=""
  while (( SECONDS - PHONE_GATE_BEGAN < max )); do
    [[ -n $(phone_gate_verdict) ]] && break
    kill -0 $PHONE_GATE_PID 2>/dev/null || break
    sleep 2
  done
  v=$(phone_gate_verdict)
  if [[ -z $v ]] && ! kill -0 $PHONE_GATE_PID 2>/dev/null; then
    # Ended without a verdict: its exit says what it could.
    wait $PHONE_GATE_PID 2>/dev/null; rc=$?
    v="away the phone check ended without a verdict (exit $rc; see $PHONE_GATE_LOG)"
  fi
  if [[ -z $v ]]; then
    # Out of time: ended with all it started, and the cut goes on.
    phone_gate_stop
    v="away no verdict in ${max} s (the phone, the queue or the build was slow; see $PHONE_GATE_LOG)"
  fi
  case $v in
    pass*)
      print -r -- "phone check: PASS ${v#pass }"
      return 0 ;;
    "fail the check did not build"*)
      # Not the phone, not a crash: the cut's own commit does not build for the phone.
      PHONE_GATE_REASON=${v#fail }
      print -r -- "phone check: ${PHONE_GATE_REASON} (the cut's commit does not build for the phone; nothing ran on it; $PHONE_GATE_OUT)"
      return 1 ;;
    fail*)
      PHONE_GATE_REASON=${v#fail }
      print -r -- "phone check: FAIL ${PHONE_GATE_REASON} (evidence and reports in $PHONE_GATE_OUT)"
      return 1 ;;
    *)
      print -r -- ""
      print -r -- "!!! PHONE CHECK NOT RUN: ${v#away } !!!"
      print -r -- "!!! This build goes out without its phone check: run scripts/phone-check.sh on the test iPhone soon. !!!"
      print -r -- ""
      return 0 ;;
  esac
}

# The stop's words for the cut's log: a build that failed is said as such, never as a phone failure.
phone_gate_words() {
  if [[ $PHONE_GATE_REASON == "the check did not build"* ]]; then
    print -r -- "the phone check did not build (${PHONE_GATE_REASON#the check did not build: })"
  else
    print -r -- "the phone check failed: $PHONE_GATE_REASON"
  fi
}
