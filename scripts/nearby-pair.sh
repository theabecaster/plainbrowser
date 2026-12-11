#!/bin/zsh
# People Nearby end to end on two simulators at once (docs/research/nearby.md, "Two-simulator
# test"): builds Plain for testing, makes two iPhone 17 simulators (plain-nearby-<lane>-a and -b),
# and runs PlainUITests/NearbyPairTests on both in parallel against the dev server. Two fresh
# accounts sign up, open People Nearby, find each other; a adds b, and b accepts in place.
#
#   PLAIN_DEV_AUTH_SECRET_FILE=<file> scripts/nearby-pair.sh [--config Debug|Release] [--keep]
#
# The dev sign-in's secret is read from that file (mode 0600, outside the worktree) and reaches
# the runner and the app's environment only. Run it on a test Mac (the job queue). Simulators
# are deleted at the end unless --keep. Output: build/pair/<config>/ (logs, result bundles, and
# the screenshots the test attached).
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"

config=Debug keep=0
while (( $# )); do
  case $1 in
    --config) config=$2; shift ;;
    --keep) keep=1 ;;
    -h|--help) sed -n '2,12p' $0; exit 0 ;;
    *) print -u2 "nearby-pair.sh: unknown argument $1"; exit 2 ;;
  esac
  shift
done
[[ $config == (Debug|Release) ]] || { print -u2 "--config is Debug or Release"; exit 2; }
secret_file=${PLAIN_DEV_AUTH_SECRET_FILE:-}
[[ -n $secret_file && -s $secret_file ]] || { print -u2 "set PLAIN_DEV_AUTH_SECRET_FILE to the dev sign-in secret's file"; exit 2; }

out=build/pair/$config
rm -rf $out && mkdir -p $out
xcodegen generate --quiet
scripts/lib/check-isolation.zsh
print "building ($config)…"
if ! xcodebuild -project Plain.xcodeproj -scheme Plain -configuration $config \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/pair-dd-$config \
    ARCHS=$(uname -m) build-for-testing > $out/build.log 2>&1; then
  grep -E 'error:' $out/build.log | sort -u | head -20 || true
  print -u2 "build failed: $out/build.log"
  exit 1
fi

type=com.apple.CoreSimulator.SimDeviceType.iPhone-17 runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-2
# Per lane: two lanes' jobs can run at once on this Mac, and each deletes only its own.
pair=plain-nearby-${${PLAIN_LANE:-${ROOT:t}}//[^A-Za-z0-9._-]/-}
typeset -A udids
cleanup() {
  (( keep )) && return
  for r in a b; do
    local u=$(sim_udid $pair-$r)
    [[ -n $u ]] && { xcrun simctl shutdown $u 2>/dev/null || true; xcrun simctl delete $u 2>/dev/null || true; }
  done
}
trap cleanup EXIT
for r in a b; do
  u=$(sim_udid $pair-$r)
  [[ -z $u ]] && u=$(sim_new $pair-$r $type $runtime)
  udids[$r]=$u
  sim_boot $u
done

# The run: fresh accounts each time (a..z and digits only, the dev sign-in's rule).
run=$(printf '%x' $(( EPOCHSECONDS % 100000000 )))
export TEST_RUNNER_PLAIN_DEV_AUTH_SECRET="$(<$secret_file)"
export TEST_RUNNER_PLAIN_NEARBY_RUN=$run
pids=()
for r in a b; do
  TEST_RUNNER_PLAIN_NEARBY_ROLE=$r xcodebuild -project Plain.xcodeproj -scheme Plain -configuration $config \
    -destination "id=${udids[$r]}" -derivedDataPath build/pair-dd-$config \
    -only-testing:PlainUITests/NearbyPairTests -resultBundlePath $out/$r.xcresult \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 400 -maximum-test-execution-time-allowance 600 \
    test-without-building > $out/$r.log 2>&1 &
  pids+=$!
done
rc=0
for r in a b; do
  if wait ${pids[1]}; then print "PASS $r"; else print "FAIL $r ($out/$r.log)"; rc=1; fi
  shift pids
done
unset TEST_RUNNER_PLAIN_DEV_AUTH_SECRET
for r in a b; do
  xcrun xcresulttool export attachments --path $out/$r.xcresult --output-path $out/shots-$r >/dev/null 2>&1 || true
  grep -E "error:|XCTAssert|failed" $out/$r.log | head -10 || true
done
exit $rc
