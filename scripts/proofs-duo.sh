#!/bin/zsh
# The Messages phase 0 proofs on the device (docs/research/messages-proofs.md). The proofs exist
# only in Debug builds, so this builds a Debug "Plain Dev" (dev.abrahamgonzalez.plainbrowser.dev),
# installed beside the TestFlight app, never over it. Every launch is isolated (-PlainTestStore):
# the proofs' tabs, history and website data never touch Plain Dev's own. Reinstall the Release
# Plain Dev afterwards with scripts/install-duo.sh (Debug is slower and not what ships).
# The device comes from PLAIN_DEVICE or scripts/local.env.
#
# Usage:
#   scripts/proofs-duo.sh install                    Debug build, install (no launch)
#   scripts/proofs-duo.sh launch [proof] [--reset]   launch on a proof: hub (default), embeds,
#                                                    cards, zoom, memory; --reset empties the
#                                                    isolated store first (results go too: pull first)
#   scripts/proofs-duo.sh pull [dir]                 copy the results (default build/proofs-duo)
#   scripts/proofs-duo.sh processes                  the device's WebKit processes now (memory proof)
#   scripts/proofs-duo.sh pull-run <id> [dir]        one unattended run's results again
#   scripts/proofs-duo.sh run-all ["note"]           unattended: every proof's driver on the device,
#                                                    results and screenshots in
#                                                    build/proofs-duo/<time>/ with summary.md, then
#                                                    the Release Plain Dev back (also on failure)
# run-all needs the device unlocked and free; it stops with exit 2 when it is locked, unreachable
# or busy (another job on it). It installs and launches only Plain Dev (and XCUITest's own runner,
# removed again at the end), and never changes a device setting. Plain keeps the screen awake
# while the proofs run. The note (default: "unattended") goes into every result.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
require_device
BUNDLE=dev.abrahamgonzalez.plainbrowser.dev
# TestIsolation.directory under -PlainTestStore, in the app's data container.
RESULTS=tmp/PlainUITestStore/PlainProofs

case "${1:-}" in
  install)
    xcodegen generate --quiet
    mkdir -p build
    if ! xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug -destination "id=$PLAIN_DEVICE" \
        -derivedDataPath build/device-debug -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
        CURRENT_PROJECT_VERSION=$(date +%y%m%d%H%M) PLAIN_BUNDLE_SUFFIX=.dev "PLAIN_DISPLAY_SUFFIX= Dev" \
        build > build/proofs-duo.log 2>&1; then
      grep -E 'error:' build/proofs-duo.log | sort -u | head -20 || true
      print -u2 "build failed; full log: build/proofs-duo.log"
      exit 1
    fi
    xcrun devicectl device install app --device "$PLAIN_DEVICE" --timeout 120 \
      build/device-debug/Build/Products/Debug-iphoneos/Plain.app
    ;;
  launch)
    proof=${2:-hub}
    extra=()
    [[ "${3:-}" == --reset ]] && extra=(-PlainResetStore)
    check_device_unlocked
    xcrun devicectl device process launch --device "$PLAIN_DEVICE" --timeout 60 --terminate-existing \
      $BUNDLE -PlainTestStore -PlainIntroSeen YES $extra -PlainProofs $proof
    ;;
  pull)
    dest=${2:-build/proofs-duo}
    mkdir -p "$dest"
    xcrun devicectl device copy from --device "$PLAIN_DEVICE" --domain-type appDataContainer \
      --domain-identifier $BUNDLE --source $RESULTS --destination "$dest"
    ls -la "$dest"
    ;;
  run-all)
    note=${2:-unattended}
    # One job on the device at a time: this run's lock, and any other xcodebuild or devicectl on it.
    LOCK=/tmp/plain-duo-proofs.lock
    if ! mkdir $LOCK 2>/dev/null; then
      print -u2 "the device is busy: another run-all holds $LOCK. Retry when it ends."
      exit 2
    fi
    others=$(pgrep -fl "(xcodebuild|devicectl).*$PLAIN_DEVICE" 2>/dev/null || true)
    if [[ -n $others ]]; then
      rmdir $LOCK
      print -u2 "the device is busy: another job uses it (an xcodebuild or devicectl on it). Retry when it ends."
      exit 2
    fi
    if ! check_device_unlocked; then
      rmdir $LOCK
      exit 2
    fi
    stamp=$(date +%Y%m%d-%H%M%S)
    out=build/proofs-duo/$stamp
    mkdir -p $out
    restore() {
      local code=$?
      # The Release Plain Dev back, whatever happened, and XCUITest's runner gone.
      echo "== reinstalling the Release Plain Dev"
      # install-duo.sh exits 0 when only the install failed (it says so): that is a failure here.
      if ! scripts/install-duo.sh --no-launch | tee $out/restore.log || ! grep -q '^installed build' $out/restore.log; then
        print -u2 "ERROR: the Release Plain Dev was NOT reinstalled; the Debug build is still on the device. Run scripts/install-duo.sh"
        (( code )) || code=3
      fi
      xcrun devicectl device uninstall app --device "$PLAIN_DEVICE" --timeout 60 \
        dev.abrahamgonzalez.plainbrowser.uitests.xctrunner > /dev/null 2>&1 || true
      rmdir $LOCK 2>/dev/null || true
      exit $code
    }
    trap restore EXIT
    trap 'exit 130' INT TERM HUP
    echo "== proofs on the device, Debug; results in $out"
    xcodegen generate --quiet
    tests_ok=1
    # PROOFS_ONLY=testCardBuild,testEmbeds runs just those drivers (for example an LTE pass).
    only=(); for t in ${(s:,:)PROOFS_ONLY:-}; do only+=(-only-testing:PlainUITests/PlainProofUITests/$t); done
    # Debug Plain Dev and the drivers, built and installed by the test action. Each test is
    # time-limited so a stuck screen cannot hold the phone.
    env TEST_RUNNER_PLAIN_PROOFS=1 TEST_RUNNER_PLAIN_PROOFS_RUN=$stamp TEST_RUNNER_PLAIN_PROOFS_NOTE="$note" \
      xcodebuild -project Plain.xcodeproj -scheme Plain -testPlan Proofs -configuration Debug \
      -destination "id=$PLAIN_DEVICE" -derivedDataPath build/device-debug -resultBundlePath $out/proofs.xcresult \
      -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
      CURRENT_PROJECT_VERSION=$(date +%y%m%d%H%M) PLAIN_BUNDLE_SUFFIX=.dev "PLAIN_DISPLAY_SUFFIX= Dev" \
      -test-timeouts-enabled YES -default-test-execution-time-allowance 900 -maximum-test-execution-time-allowance 2700 \
      -enableCodeCoverage NO "${only[@]}" test > $out/xcodebuild.log 2>&1 || tests_ok=0
    if [[ ! -d $out/proofs.xcresult ]]; then
      grep -E 'error:|locked|Unlock' $out/xcodebuild.log | sort -u | head -20 || true
      print -u2 "no test results; log: $out/xcodebuild.log"
      exit 1
    fi
    echo "== pulling results"
    mkdir -p $out/results $out/shots
    pulled=1
    xcrun devicectl device copy from --device "$PLAIN_DEVICE" --domain-type appDataContainer \
      --domain-identifier $BUNDLE --source tmp/PlainProofResults/$stamp --destination $out/results \
      > $out/pull.log 2>&1 || { print -u2 "results not pulled (log: $out/pull.log); they stay on the device: scripts/proofs-duo.sh pull-run $stamp $out/results"; pulled=0; }
    scripts/lib/proofs-report.zsh $out
    (( pulled )) || exit 1
    (( tests_ok )) || { print -u2 "some drivers failed; see $out/summary.md"; exit 1; }
    ;;
  pull-run)
    # One unattended run's results (the id run-all printed), when its own pull failed.
    run=${2:?usage: pull-run <id> [dir]}
    dest=${3:-build/proofs-duo/$run/results}
    mkdir -p "$dest"
    xcrun devicectl device copy from --device "$PLAIN_DEVICE" --domain-type appDataContainer \
      --domain-identifier $BUNDLE --source tmp/PlainProofResults/$run --destination "$dest"
    ;;
  processes)
    xcrun devicectl device info processes --device "$PLAIN_DEVICE" -q -j - 2>/dev/null \
      | jq -r '.result.runningProcesses[] | select(.executable | test("WebKit|Plain.app")) | "\(.processIdentifier) \(.executable)"'
    ;;
  *)
    sed -n 2,27p "$0"
    exit 1
    ;;
esac
