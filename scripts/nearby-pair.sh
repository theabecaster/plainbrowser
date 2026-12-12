#!/bin/zsh
# People Nearby end to end on two simulators at once (docs/research/nearby.md, "Two-simulator
# test"): builds Plain for testing, claims sets 1 and 2 (two iPhone 17 simulators from the Mac's
# sets), and runs PlainUITests/NearbyPairTests on both in parallel against the dev server. Two
# fresh accounts sign up, open People Nearby, find each other; a adds b, and b accepts in place.
#
#   PLAIN_DEV_AUTH_SECRET_FILE=<file> scripts/nearby-pair.sh [--config Debug|Release] [--keep]
#
# The dev sign-in's secret is read from that file (mode 0600, outside the worktree) and reaches
# the runner and the app's environment only. Run it on a whole test Mac (PLAIN_REMOTE_SLOTS=2)
# that has two simulator sets. Both simulators are always shut down at the end (never deleted;
# --keep is a no-op). Output: build/pair/<config>/ (logs, result bundles, attached screenshots).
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
if (( keep )); then
  print -u2 "nearby-pair: --keep is ignored (shared set simulators are always shut down on exit)"
fi
if [[ -n ${PLAIN_SIM_SETS:-} ]]; then
  [[ $PLAIN_SIM_SETS =~ '^[1-9][0-9]*$' ]] || { print -u2 "nearby-pair: PLAIN_SIM_SETS must be a positive integer: $PLAIN_SIM_SETS"; exit 2; }
  sets=$PLAIN_SIM_SETS
else
  sets=$(_sim_set_pin_sets)
fi
if (( sets < 2 )); then
  print -u2 "nearby-pair needs a Mac with two simulator sets"
  exit 2
fi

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
PLAIN_SIM_SET=1 sim_set_claim
sim_set_claim_extra 2 || exit 1
typeset -A udids
cleanup() {
  sim_set_release_devices
}
trap cleanup EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
udids[a]=$(sim_set_device_in 1 $type $runtime) || exit 1
udids[b]=$(sim_set_device_in 2 $type $runtime) || exit 1
for r in a b; do
  sim_set_reset ${udids[$r]} $runtime || exit 1
  sim_boot ${udids[$r]} || exit 1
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
