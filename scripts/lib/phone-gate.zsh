# The phone check as a TestFlight cut runs it (scripts/testflight.sh; docs/testing.md, "The phone
# check"): started beside the archive, waited for before the upload, at most PLAIN_PHONE_GATE_MAX
# seconds (default 600) from its start.
#   pass                      -> go on
#   fail (a crash, a check)   -> stop the upload, with the reason; the phone's reports stay in the out dir
#   away (no phone, locked, not paired) or no verdict in time -> said loudly, and go on: a cut
#                                never hangs on the cable
# PLAIN_PHONE_CHECK_CMD stands in for the queue command (the self-test, scripts/lib/phone-gate-test.zsh).

# phone_gate_start <out-dir> <lane>: starts it in the background.
phone_gate_start() {
  PHONE_GATE_OUT=$1
  local lane=$2
  mkdir -p $PHONE_GATE_OUT
  rm -f $PHONE_GATE_OUT/verdict
  PHONE_GATE_LOG=$PHONE_GATE_OUT/phone-check.log
  PHONE_GATE_BEGAN=$SECONDS
  if [[ -n ${PLAIN_PHONE_CHECK_CMD:-} ]]; then
    zsh -c "$PLAIN_PHONE_CHECK_CMD" phone-gate "$PHONE_GATE_OUT" > $PHONE_GATE_LOG 2>&1 &
  else
    PLAIN_PRIORITY=1 PLAIN_NO_XCODEGEN=1 zsh $HOME/.claude/scripts/plain-remote.zsh device "$lane" \
      "PLAIN_NO_XCODEGEN=1 scripts/phone-check.sh --out $PHONE_GATE_OUT" > $PHONE_GATE_LOG 2>&1 &
  fi
  PHONE_GATE_PID=$!
}

# phone_gate_wait: 0 go on, 1 stop. Prints what it found; PHONE_GATE_REASON holds a stop's reason.
phone_gate_wait() {
  local max=${PLAIN_PHONE_GATE_MAX:-600} v="" rc
  PHONE_GATE_REASON=""
  while (( SECONDS - PHONE_GATE_BEGAN < max )); do
    [[ -s $PHONE_GATE_OUT/verdict ]] && break
    kill -0 $PHONE_GATE_PID 2>/dev/null || break
    sleep 2
  done
  [[ -s $PHONE_GATE_OUT/verdict ]] && v=$(<$PHONE_GATE_OUT/verdict)
  if [[ -z $v ]] && ! kill -0 $PHONE_GATE_PID 2>/dev/null; then
    # Ended without a verdict: its exit says what it could (3: away).
    wait $PHONE_GATE_PID; rc=$?
    v="away the phone check ended without a verdict (exit $rc; see $PHONE_GATE_LOG)"
  fi
  if [[ -z $v ]]; then
    # Out of time: ended (the queue's client takes its job with it), and the cut goes on.
    kill $PHONE_GATE_PID 2>/dev/null
    v="away no verdict in ${max} s (the phone, the queue or the build was slow; see $PHONE_GATE_LOG)"
  fi
  case $v in
    pass*)
      print -r -- "phone check: PASS ${v#pass }"
      return 0 ;;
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
