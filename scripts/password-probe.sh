#!/bin/zsh
# The device probe of iOS's own password saving (docs/research/passwords-probe.md): a Debug build
# of this tree under the production bundle id, the one Apple granted the web-browser entitlement
# to, signed for development, on the wired test iPhone. It installs as "Plain Probe", beside
# Plain Dev (another bundle id: Plain Dev and its data are not touched), and runs with an
# in-memory store, so it reads and writes nothing of Plain's own: no iCloud, no Messages, no disk.
#
#   scripts/password-probe.sh install     build, install and launch the probe
#   scripts/password-probe.sh relaunch    launch the installed probe again (no build)
#   scripts/password-probe.sh report      copy the probe's report off the phone and print it
#   scripts/password-probe.sh uninstall   remove the app and its data from the phone
#
# `install --over` installs over an app with the production id that is already on the phone (the
# TestFlight app), so the build sits on that app's real data. The build guards itself
# (`TestBuildGuard`): opened any other way than by this script it shows one screen and touches
# nothing, and its share and notification extensions do nothing. After `--over`, `uninstall`
# refuses: removing the app would delete the real data. The way back is updating from TestFlight.
#
# Run it through the device queue:
#   ~/.claude/scripts/plain-remote.zsh device passwords 'scripts/password-probe.sh install'
# The device comes from PLAIN_DEVICE or scripts/local.env. It refuses to install over an app with
# the production bundle id that is already on the phone (a TestFlight install and its data);
# `install --over` goes ahead anyway.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
require_device
BUNDLE=dev.abrahamgonzalez.plainbrowser
OUT=build/password-probe
# Written by `install --over`, per phone: this build sits on a real install's data. Twice: in
# build/ (where the lane looks) and in the repository's shared git folder, which no cleanup of
# build output or of this worktree removes.
OVER_MARK=$OUT/installed-over-$PLAIN_DEVICE
OVER_MARK_KEPT=$(git rev-parse --path-format=absolute --git-common-dir)/plain-probe-installed-over-$PLAIN_DEVICE
installed_over() { [[ -f $OVER_MARK || -f $OVER_MARK_KEPT ]]; }

launch_probe() {
  if ! check_device_unlocked; then
    echo "unlock the phone, then: scripts/password-probe.sh relaunch"
    exit 1
  fi
  # Both arguments, always: without them the build shows its stopped screen and does nothing.
  xcrun devicectl device process launch --device "$PLAIN_DEVICE" --timeout 60 --terminate-existing \
    $BUNDLE -- -PlainPasswordSaveProbe -PlainInMemoryStore -PlainIntroSeen YES > /dev/null
  echo "launched. Follow docs/research/passwords-probe.md, \"What the person does\"; then: scripts/password-probe.sh report"
}

case "${1:-}" in
install)
  mkdir -p $OUT
  if [[ "${2:-}" == --over ]]; then
    # Before anything else, and never removed by this script: uninstall must refuse from now on.
    date > $OVER_MARK
    date > $OVER_MARK_KEPT
  else
    if ! xcrun devicectl device info apps --device "$PLAIN_DEVICE" --timeout 60 > $OUT/apps.txt 2>&1; then
      print -u2 "could not list the phone's apps (locked or unreachable?); log: $OUT/apps.txt"
      exit 1
    fi
    if grep -qE "(^|[[:space:]])$BUNDLE([[:space:]]|$)" $OUT/apps.txt; then
      print -u2 "an app with the id $BUNDLE is already on the phone (the TestFlight app?)."
      print -u2 "Installing would replace it. Remove it first, or run: scripts/password-probe.sh install --over"
      exit 1
    fi
  fi
  xcodegen generate --quiet
  # Debug: the probe is compiled in Debug builds only. No bundle suffix: the production id and
  # Plain/Plain.entitlements, with the web-browser key. Automatic signing asks for a development
  # profile of that id. The dev sign-in secret is left out of a build that names production.
  if ! xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug -destination "id=$PLAIN_DEVICE" \
      -derivedDataPath build/probe-device -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
      CURRENT_PROJECT_VERSION=$(date +%y%m%d%H%M) PLAIN_BUNDLE_SUFFIX= "PLAIN_DISPLAY_SUFFIX= Probe" PLAIN_DEV_AUTH_SECRET= \
      build > $OUT/build.log 2>&1; then
    grep -E 'error:' $OUT/build.log | sort -u | head -20 || true
    print -u2 "build failed; full log: $OUT/build.log"
    print -u2 "If it says the profile \"doesn't include the Default Web Browser capability\": a development"
    print -u2 "profile can't carry the entitlement for this team; see docs/research/passwords-probe.md, \"If signing fails\"."
    exit 1
  fi
  app=build/probe-device/Build/Products/Debug-iphoneos/Plain.app
  # What the build was really signed with: the probe is worth nothing without the key.
  if ! codesign -d --entitlements - "$app" 2>/dev/null | grep -q 'com.apple.developer.web-browser'; then
    print -u2 "the build is signed without com.apple.developer.web-browser; not installing"
    exit 1
  fi
  xcrun devicectl device install app --device "$PLAIN_DEVICE" --timeout 120 "$app" > $OUT/install.log 2>&1 || {
    grep -iE 'error|locked|unavailable|timed out' $OUT/install.log | head -5 || true
    print -u2 "built but not installed (phone locked or unreachable); log: $OUT/install.log"
    exit 1
  }
  echo "installed Plain Probe ($BUNDLE), signed with the web-browser entitlement"
  installed_over && echo "installed OVER the app that was there: never uninstall it; update from TestFlight to go back"
  launch_probe
  ;;
relaunch)
  launch_probe
  ;;
report)
  mkdir -p $OUT
  xcrun devicectl device copy from --device "$PLAIN_DEVICE" --timeout 60 --domain-type appDataContainer \
    --domain-identifier $BUNDLE --source tmp/password-probe.txt --destination $OUT/report.txt > $OUT/copy.log 2>&1 || {
    print -u2 "could not read the report (app not installed, or nothing done yet); log: $OUT/copy.log"
    exit 1
  }
  cat $OUT/report.txt
  echo
  echo "saved: $OUT/report.txt"
  ;;
uninstall)
  if installed_over; then
    print -u2 "REFUSED: this probe was installed with --over, on top of the owner's real Plain."
    print -u2 "Removing the app would delete his real Plain data (tabs, history, Messages, everything in its container)."
    print -u2 "The way back is updating Plain from TestFlight on the phone: that replaces this build and keeps the data."
    print -u2 "(The marks are $OVER_MARK and $OVER_MARK_KEPT; this script never removes them.)"
    exit 1
  fi
  xcrun devicectl device uninstall app --device "$PLAIN_DEVICE" --timeout 60 $BUNDLE
  rm -rf build/probe-device
  echo "removed $BUNDLE from the phone and its build here. Delete the entry plain-probe at example.com in the phone's Passwords app by hand."
  ;;
*)
  print -u2 "usage: scripts/password-probe.sh install [--over] | relaunch | report | uninstall"
  exit 2
  ;;
esac
