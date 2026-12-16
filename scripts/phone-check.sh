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
#   PLAIN_PRIORITY=1 ~/.claude/scripts/plain-remote.zsh device <lane> 'scripts/phone-check.sh --out <dir>'
#   --out <dir>       where the verdict, the evidence, the result bundle and any crash report go
#                     (default build/phone-check)
#   --no-reinstall    leave the Debug build (a lane looking at a failure)
# <dir>/verdict is written the moment the checks end, before the reinstall:
#   pass <evidence>  |  fail <reason>  |  away <reason> (no phone, locked, not paired, not answering)
# Exit: 0 pass, 1 fail, 3 away, 2 usage. PLAIN_NO_XCODEGEN=1: never regenerate the project (an
# archive is building beside it).
set -uo pipefail
source "${0:A:h}/lib/common.zsh"
env_device=${PLAIN_DEVICE:-}
[[ -f scripts/local.env ]] && source scripts/local.env
PLAIN_DEVICE=${env_device:-${PLAIN_DEVICE:-}}

OUT=build/phone-check REINSTALL=1
while (( $# )); do
  case $1 in
    --out) (( $# >= 2 )) || exit 2; OUT=$2; shift 2 ;;
    --no-reinstall) REINSTALL=0; shift ;;
    *) print -u2 "usage: scripts/phone-check.sh [--out <dir>] [--no-reinstall]"; exit 2 ;;
  esac
done
mkdir -p $OUT
rm -f $OUT/verdict $OUT/evidence.txt
verdict() { print -r -- "$*" > $OUT/verdict; print -r -- "phone check: $*"; }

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
if ! xcrun devicectl device info details --device "$PLAIN_DEVICE" --timeout 20 --json-output $OUT/device.json >/dev/null 2>&1; then
  verdict "away the test phone does not answer (cable, Wi-Fi or pairing)"
  exit 3
fi
if xcrun devicectl device info lockState --device "$PLAIN_DEVICE" --timeout 20 --json-output $OUT/lock.json >/dev/null 2>&1 \
    && [[ $(jq -r '.result.unlockedSinceBoot // true' $OUT/lock.json 2>/dev/null) == false ]]; then
  verdict "away the test phone has not been unlocked since it started"
  exit 3
fi

since=$(date +%s)
[[ ${PLAIN_NO_XCODEGEN:-} == 1 && -d Plain.xcodeproj ]] || xcodegen generate --quiet
rm -rf $OUT/phone-check.xcresult
xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug -destination "id=$PLAIN_DEVICE" \
  -derivedDataPath build/phone-check-debug -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  PLAIN_BUNDLE_SUFFIX=.dev "PLAIN_DISPLAY_SUFFIX= Dev" \
  test ${TESTS/#/-only-testing:} -resultBundlePath $OUT/phone-check.xcresult > $OUT/xcodebuild.log 2>&1
rc=$?
grep -hE "^PHONECHECK|^PHONEMOTION" $OUT/xcodebuild.log | sort -u > $OUT/evidence.txt

# Plain's crash reports on the phone since the run began, kept.
crashes=()
if xcrun devicectl device info files --device "$PLAIN_DEVICE" --domain-type systemCrashLogs --json-output $OUT/crash-list.json >/dev/null 2>&1; then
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
    xcrun devicectl device copy from --device "$PLAIN_DEVICE" --domain-type systemCrashLogs --source "$c" \
      --destination "$OUT/${c:t}" >/dev/null 2>&1 || print "phone check: could not copy $c"
  done
fi

ran=$(grep -cE "Test Case .*(passed|failed)" $OUT/xcodebuild.log)
failedtests=(${(f)"$(grep -oE "Test Case '-\[PlainUITests\.[A-Za-z]+ [A-Za-z]+\]' failed" $OUT/xcodebuild.log | sed -E "s/Test Case '-\[PlainUITests\.([A-Za-z]+) ([A-Za-z]+)\]' failed/\1\/\2/" | sort -u)"})
code=0
if (( rc == 0 && ${#crashes} == 0 && ran == ${#TESTS} )); then
  verdict "pass $(tr '\n' ';' < $OUT/evidence.txt)"
elif (( ran == 0 )) && grep -qiE "is locked|passcode|not paired|pairing|Unable to find a destination|device is (busy|unavailable)|could not be found" $OUT/xcodebuild.log; then
  verdict "away the phone could not run the tests: $(grep -iE "is locked|passcode|not paired|pairing|Unable to find a destination|device is (busy|unavailable)|could not be found" $OUT/xcodebuild.log | head -1 | cut -c1-160)"
  code=3
else
  reason="${#failedtests} of ${#TESTS} failed${failedtests:+: ${(j:, :)failedtests}}"
  (( ${#crashes} )) && reason+="; Plain crashed on the phone (${(j:, :)${crashes:t}}, kept in $OUT)"
  (( ran < ${#TESTS} )) && reason+="; $ran of ${#TESTS} ran (xcodebuild exit $rc)"
  verdict "fail $reason"
  code=1
fi

# A normal Plain Dev back on the phone, in a build folder of its own.
if (( REINSTALL )); then
  if PLAIN_DEVICE_DERIVED=build/phone-check-release PLAIN_NO_XCODEGEN=1 scripts/install-duo.sh --no-launch > $OUT/reinstall.log 2>&1; then
    print "phone check: normal Plain Dev back on the phone ($(tail -1 $OUT/reinstall.log))"
  else
    print "phone check: the normal Plain Dev did not go back (see $OUT/reinstall.log)"
  fi
fi
exit $code
