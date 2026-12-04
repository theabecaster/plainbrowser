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
  processes)
    xcrun devicectl device info processes --device "$PLAIN_DEVICE" -q -j - 2>/dev/null \
      | jq -r '.result.runningProcesses[] | select(.executable | test("WebKit|Plain.app")) | "\(.processIdentifier) \(.executable)"'
    ;;
  *)
    sed -n 2,16p "$0"
    exit 1
    ;;
esac
