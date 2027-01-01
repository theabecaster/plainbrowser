#!/bin/zsh
# The phone check (docs/testing.md, "The phone check"): before every TestFlight cut, what a
# simulator cannot prove, on the test iPhone (never the owner's Duo). b91 passed every simulator
# test and crashed on every phone at the Passport's first motion sample. Each check proves that the
# hardware answered (counts from Debug's `-PlainHardwareProbe`):
#   a  the Passport card with live motion: samples counted, turns, 5 reopenings, background
#      (PassportFlipTests/testOnAPhoneWithItsOwnMotion)
#   b  a held message: its haptic asked for, the haptic engine started (PhoneCheckTests)
#   c  a countdown's Live Activity: started with an id, verified, ended (PhoneCheckTests)
#   d  the Passport's scanner: camera frames counted (PhoneCheckTests)
# A Debug Plain Dev runs them; a normal Plain Dev (Release) goes back on the phone after. Plain
# Dev's account is never touched: the checks use made-up data and no sign-in.
#
# Through the queue's device host only (scripts/testflight.sh runs it beside the archive):
#   PLAIN_PRIORITY=1 PLAIN_REMOTE_OUT=<dir> ~/.claude/scripts/plain-remote.zsh device <lane> scripts/phone-check.sh
#   --out <dir>       where the verdict, the evidence, the result bundle and any crash report go
#                     (default the queue's PLAIN_REMOTE_OUT, else build/phone-check)
#   --no-reinstall    leave the Debug build (a lane looking at a failure)
#   --token <t>       the cut's token, first on the verdict's line (a late run never answers another cut)
# <dir>/verdict is written the moment the checks end, before the reinstall:
#   <token> pass <evidence>  |  <token> fail <reason>  |  <token> away <reason> (no phone, locked,
#   not paired, not answering, under 1 GB free)
# <dir>/restore says whether the normal Plain Dev is back (its build number read back from the phone).
# Exit: 0 pass, 1 fail, 3 away, 4 pass but the normal Plain Dev did not go back, 2 usage.
# PLAIN_NO_XCODEGEN=1: never regenerate the project (an archive is building beside it). Every call to
# the phone is bounded (devicectl 30 s, the tests 8 minutes): the gate waits 10 minutes at most.
set -uo pipefail
source "${0:A:h}/lib/common.zsh"
env_device=${PLAIN_DEVICE:-}
[[ -f scripts/local.env ]] && source scripts/local.env
PLAIN_DEVICE=${env_device:-${PLAIN_DEVICE:-}}

OUT=${PLAIN_REMOTE_OUT:-build/phone-check} REINSTALL=1 TOKEN=-
while (( $# )); do
  case $1 in
    --out) (( $# >= 2 )) || exit 2; OUT=$2; shift 2 ;;
    --no-reinstall) REINSTALL=0; shift ;;
    --token) (( $# >= 2 )) || exit 2; TOKEN=$2; shift 2 ;;
    *) print -u2 "usage: scripts/phone-check.sh [--out <dir>] [--no-reinstall] [--token <t>]"; exit 2 ;;
  esac
done
mkdir -p $OUT
rm -f $OUT/verdict $OUT/evidence.txt $OUT/restore
verdict() { print -r -- "$TOKEN $*" > $OUT/verdict; print -r -- "phone check: $*"; }
# Bounded calls: a phone that stops answering never holds the cut.
bounded() { local s=$1; shift; perl -e 'alarm shift; exec @ARGV' $s "$@"; }
dc() { bounded 30 xcrun devicectl "$@"; }

TESTS=(
  PlainUITests/PassportFlipTests/testOnAPhoneWithItsOwnMotion
  PlainUITests/PhoneCheckTests/testAHeldMessagePlaysItsHaptic
  PlainUITests/PhoneCheckTests/testACountdownLiveActivityStartsAndEnds
  PlainUITests/PhoneCheckTests/testTheScannerGetsCameraFrames
)

# The phone: set, never the Duo, answering, unlocked.
[[ -n $PLAIN_DEVICE ]] || { verdict "away no test phone set (PLAIN_DEVICE)"; exit 3; }
if [[ -n ${PLAIN_DUO_DEVICE:-} && $PLAIN_DEVICE == $PLAIN_DUO_DEVICE ]]; then
  verdict "away PLAIN_DEVICE is the owner's Duo: the phone check never runs there"
  exit 3
fi
if ! dc device info details --device "$PLAIN_DEVICE" --timeout 20 --json-output $OUT/device.json >/dev/null 2>&1; then
  verdict "away the test phone does not answer (cable, Wi-Fi or pairing)"
  exit 3
fi
if dc device info lockState --device "$PLAIN_DEVICE" --timeout 20 --json-output $OUT/lock.json >/dev/null 2>&1 \
    && [[ $(jq -r '.result.passcodeRequired == true' $OUT/lock.json 2>/dev/null) == true ]]; then
  verdict "away the test phone is locked"
  exit 3
fi
# Room for the two installs: a full phone says so, never an install error counted as a failure
# (b145, 2026-12-23). A phone that does not say how much is free is checked as before.
# PLAIN_PHONE_FREE_CMD stands in for the question (the self-test).
free=$(bounded 20 "${PLAIN_PHONE_FREE_CMD:-scripts/lib/phone-free.py}" "$PLAIN_DEVICE" 2>/dev/null)
if [[ $free == <-> ]] && (( free < 1000 )); then
  verdict "away the test iPhone is full: $free MB free"
  exit 3
fi

since=$(date +%s)
# Never on: a project left from an earlier job would build, and answer for other code.
if ! [[ ${PLAIN_NO_XCODEGEN:-} == 1 && -d Plain.xcodeproj ]] && ! xcodegen generate --quiet; then
  verdict "fail the check did not build: xcodegen could not make the project"
  exit 1
fi
rm -rf $OUT/phone-check.xcresult
bounded 480 xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug -destination "id=$PLAIN_DEVICE" \
  -derivedDataPath build/phone-check-debug -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  PLAIN_BUNDLE_SUFFIX=.dev "PLAIN_DISPLAY_SUFFIX= Dev" -enableCodeCoverage NO -collect-test-diagnostics never \
  test ${TESTS/#/-only-testing:} -resultBundlePath $OUT/phone-check.xcresult > $OUT/xcodebuild.log 2>&1
rc=$?
grep -hE "^PHONECHECK|^PHONEMOTION" $OUT/xcodebuild.log | sort -u > $OUT/evidence.txt

# Plain's crash reports on the phone since the run began, kept.
crashes=()
if dc device info files --device "$PLAIN_DEVICE" --domain-type systemCrashLogs --json-output $OUT/crash-list.json >/dev/null 2>&1; then
  crashes=(${(f)"$(python3 - $since $OUT/crash-list.json <<'PY'
import datetime, json, re, sys
since = int(sys.argv[1])
for f in json.load(open(sys.argv[2])).get("result", {}).get("files", []):
    p = f.get("relativePath", "")
    m = re.search(r"(?:^|/)(Plain[^/]*)-(\d{4}-\d\d-\d\d-\d{6})\.ips$", p)
    if m and datetime.datetime.strptime(m.group(2), "%Y-%m-%d-%H%M%S").timestamp() >= since - 60:
        print(p)
PY
)"})
  for c in $crashes; do
    dc device copy from --device "$PLAIN_DEVICE" --domain-type systemCrashLogs --source "$c" \
      --destination "$OUT/${c:t}" >/dev/null 2>&1 || print "phone check: could not copy $c"
  done
fi

ran=$(grep -cE "Test Case .*(passed|failed)" $OUT/xcodebuild.log)
failedtests=(${(f)"$(grep -oE "Test Case '-\[PlainUITests\.[A-Za-z]+ [A-Za-z]+\]' failed" $OUT/xcodebuild.log | sed -E "s/Test Case '-\[PlainUITests\.([A-Za-z]+) ([A-Za-z]+)\]' failed/\1\/\2/" | sort -u)"})
code=0
if (( rc == 0 && ${#crashes} == 0 && ran == ${#TESTS} )); then
  verdict "pass $(tr '\n' ';' < $OUT/evidence.txt)"
elif (( ran == 0 && ${#crashes} == 0 )) && grep -qE "BUILD FAILED|TEST BUILD FAILED|Testing cancelled because the build failed" $OUT/xcodebuild.log; then
  # The cut's commit does not build for the phone: no phone, no crash, nothing checked.
  verdict "fail the check did not build: $(grep -E " error:" $OUT/xcodebuild.log | sort -u | head -1 | sed -E 's|^.*/||' | cut -c1-200)"
  code=1
elif (( ran == 0 && ${#crashes} == 0 )) && grep -qiE "is locked|passcode|not paired|pairing|Unable to find a destination|device is (busy|unavailable)|could not be found" $OUT/xcodebuild.log; then
  verdict "away the phone could not run the tests: $(grep -iE "is locked|passcode|not paired|pairing|Unable to find a destination|device is (busy|unavailable)|could not be found" $OUT/xcodebuild.log | head -1 | cut -c1-160)"
  code=3
else
  reason="${#failedtests} of ${#TESTS} failed${failedtests:+: ${(j:, :)failedtests}}"
  (( ${#crashes} )) && reason+="; Plain crashed on the phone (${(j:, :)${crashes:t}}, kept in $OUT)"
  (( ran < ${#TESTS} )) && reason+="; $ran of ${#TESTS} ran (xcodebuild exit $rc)"
  verdict "fail $reason"
  code=1
fi

# A normal Plain Dev back on the phone, in a build folder of its own, read back by its build number.
if (( REINSTALL )); then
  restore=$(date +%y%m%d%H%M)
  PLAIN_DEVICE_DERIVED=build/phone-check-release PLAIN_NO_XCODEGEN=1 bounded 900 scripts/install-duo.sh --no-launch $restore > $OUT/reinstall.log 2>&1
  dc device info apps --device "$PLAIN_DEVICE" --bundle-id dev.abrahamgonzalez.plainbrowser.dev --json-output $OUT/apps.json >/dev/null 2>&1
  back=$(jq -r '[.result.apps[]?.bundleVersion] | first // empty' $OUT/apps.json 2>/dev/null)
  if [[ $back == $restore ]]; then
    print -r -- "ok $restore" > $OUT/restore
    print "phone check: normal Plain Dev back on the phone (build $restore)"
  else
    print -r -- "failed: the phone has build ${back:-none}, not $restore ($OUT/reinstall.log)" > $OUT/restore
    print "phone check: !!! the normal Plain Dev did not go back: the phone has build ${back:-none}, not $restore ($OUT/reinstall.log) !!!"
    (( code == 0 )) && code=4
  fi
fi
exit $code
