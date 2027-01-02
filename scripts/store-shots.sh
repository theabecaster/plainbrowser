#!/bin/zsh
# The App Store screenshots, regenerated: real captures of Plain (PlainUITests/StoreShotsTests)
# on the Mac's simulator set (one device per required display size), framed with the headlines in
# scripts/store-shots.json (scripts/store-frame.swift). docs/app-review-guide.md, "Screenshots".
#
#   scripts/store-shots.sh [--only iphone,ipad,duo] [--no-build] [--out <dir>]
#
# Run it on a test Mac through the job queue:
#   ~/.claude/scripts/plain-remote.zsh mac2 store-listing 'scripts/store-shots.sh'   (the duo row needs Device Hub on that Mac)
# then bring back build/store-shots (raw/ and framed/<size>/). The framed PNGs are what
# App Store Connect gets, at exactly the pixel size of each display type.
#
# Sizes (App Store Connect Help, "Screenshot specifications", read 2026-12-07):
#   iphone  6.9" (API set APP_IPHONE_67)                iPhone 18 Pro Max  1320x2868 portrait
#   ipad    APP_IPAD_PRO_3GEN_129 set (13")              iPad Pro 13-inch (M5) 2064x2752 portrait
#   duo     iPhone Duo inner display, 2853x2007 landscape (Asset Library, IPHONE_DUO), opened in Device Hub
# The pages are made-up sites (scripts/store-site/sites, *.example): server.py serves them over
# TLS on this Mac's loopback as an HTTP CONNECT proxy, Plain uses it through -PlainDemoProxy, and
# a throwaway root certificate (store-site/make-cert.sh) is trusted by the claimed set's
# simulator only (reset before use and shut down after; the server is removed here). No network needed.
set -euo pipefail
cd "${0:A:h}/.."
source scripts/lib/common.zsh
source scripts/lib/sim.zsh

only=iphone,ipad,duo build=1 out=build/store-shots
while (( $# )); do
  case $1 in
    --only) only=$2; shift 2 ;;
    --no-build) build=0; shift ;;
    --out) out=$2; shift 2 ;;
    *) print -u2 "usage: $0 [--only iphone,ipad,duo] [--no-build] [--out <dir>]"; exit 2 ;;
  esac
done

RUNTIME=$(sim_runtime_for com.apple.CoreSimulator.SimDeviceType.iPhone-17) || exit 1
DUO_RUNTIME=$(sim_runtime_for com.apple.CoreSimulator.SimDeviceType.iPhone-Duo) || exit 1
# key: device type, runtime, frame width x height, corner fraction of the shot's short side, wide
typeset -A devices=(
  iphone "iPhone-18-Pro-Max $RUNTIME 1320 2868 0.125 0"
  ipad   "iPad-Pro-13-inch-M5-12GB $RUNTIME 2064 2752 0.028 1"
  duo    "iPhone-Duo $DUO_RUNTIME 2853 2007 0.045 1"
)

mkdir -p $out/raw $out/framed
(( build )) && scripts/build.sh

PLAIN_SIM_SET=${PLAIN_SIM_SET:-1} sim_set_claim
server=""
duo_open=""
duo_open_udid=""
cleanup() {
  local u state=""
  if [[ -n $duo_open ]]; then
    if [[ -n $duo_open_udid ]]; then
      state=$(_sim_device_state "$duo_open_udid") || state=""
    fi
    if [[ -z $duo_open_udid || $state == Booted ]]; then
      if scripts/duo-fold.sh "$duo_open" Closed >/dev/null 2>&1 \
         || scripts/duo-fold.sh "$duo_open" Closed >/dev/null 2>&1; then
        duo_open=""
        duo_open_udid=""
      else
        print -u2 "store-shots: could not fold $duo_open back Closed on exit"
      fi
    fi
  fi
  for u in $SIM_SET_USED; do
    [[ -n $u ]] || continue
    with_timeout 60 xcrun simctl status_bar "$u" clear 2>/dev/null || true
  done
  sim_set_release_devices
  [[ -n $server ]] && kill $server 2>/dev/null || true
  rm -rf "$out/cert" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP

# The made-up web: a certificate for its hosts and the proxy that serves them.
rm -rf $out/cert
scripts/store-site/make-cert.sh $out/cert
port=$(/usr/bin/python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
/usr/bin/python3 -I scripts/store-site/server.py $port $out/cert/cert.pem $out/cert/key.pem > $out/raw/store-site.log 2>&1 &
server=$!

failed=0
close_duo() {
  local sim_name=$1 was_opened=${2:-1} rc1=0 rc2=0
  scripts/duo-fold.sh "$sim_name" Closed >> "$out/raw/duo-fold.log" 2>&1 || rc1=$?
  if (( rc1 == 0 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  scripts/duo-fold.sh "$sim_name" Closed >> "$out/raw/duo-fold.log" 2>&1 || rc2=$?
  if (( rc2 == 0 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  if (( ! was_opened && rc1 == 3 && rc2 == 3 )); then
    duo_open=""
    duo_open_udid=""
    return 0
  fi
  print -u2 "duo: could not fold Duo back Closed after retry (see $out/raw/duo-fold.log)"
  failed=1
  return 1
}
nl=$'\n'
for key in ${(s:,:)only}; do
  [[ -n ${devices[$key]:-} ]] || { print -u2 "unknown size: $key"; exit 2; }
  read -r type runtime fw fh corner wide <<<"${devices[$key]}"
  devtype=com.apple.CoreSimulator.SimDeviceType.$type
  udid=$(sim_set_device $devtype $runtime) || exit 1
  name=$(sim_set_name $SIM_SET $devtype) || exit 1
  sim_set_reset $udid $runtime || exit 1
  sim_boot $udid || exit 1
  with_timeout 60 xcrun simctl ui $udid appearance light
  with_timeout 60 xcrun simctl keychain $udid add-root-cert $out/cert/ca.pem
  # Apple's own screenshots' status bar: 9:41, full signal, a full battery.
  with_timeout 60 xcrun simctl status_bar $udid override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --operatorName "" --batteryState discharging --batteryLevel 100
  if [[ $key == duo ]]; then
    duo_open=$name
    duo_open_udid=$udid
    open_rc=0
    scripts/duo-fold.sh "$name" Open > $out/raw/duo-fold.log 2>&1 || open_rc=$?
    if (( open_rc != 0 )); then
      print -u2 "duo: Device Hub could not open the fold (see $out/raw/duo-fold.log); skipped"
      failed=1
      if (( open_rc == 3 )); then
        # Open failed before pressing any button: nothing changed.
        duo_open=""
        duo_open_udid=""
      else
        close_duo "$name" 1 || exit 1
      fi
      with_timeout 60 xcrun simctl status_bar "$udid" clear 2>/dev/null || true
      _sim_set_shutdown "$udid" || {
        print -u2 "store-shots: failed to shut down $name ($udid)"
        exit 1
      }
      continue
    fi
    sleep 3
  fi
  dir=$out/raw/$key
  rm -rf $dir; mkdir -p $dir
  result=$dir/result.xcresult
  env TEST_RUNNER_PLAIN_STORE_SHOTS=1 TEST_RUNNER_PLAIN_STORE_WIDE=$wide TEST_RUNNER_PLAIN_STORE_PROXY=$port TEST_RUNNER_PLAIN_STORE_SIZE=$key \
    xcodebuild -project Plain.xcodeproj -scheme Plain -destination "id=$udid" -derivedDataPath build/sim \
    -resultBundlePath $result -only-testing:PlainUITests/StoreShotsTests \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 240 \
    test-without-building > $dir/xcodebuild.log 2>&1 || { print -u2 "$key: a test failed (see $dir/xcodebuild.log)"; failed=1; }
  if xcrun xcresulttool export attachments --path $result --output-path $dir/attachments >/dev/null 2>&1; then
    jq -r '.[].attachments[] | [.exportedFileName, .suggestedHumanReadableName] | @tsv' $dir/attachments/manifest.json \
      | while IFS=$'\t' read -r file label; do
        [[ $file == *.png || $file == *.jpeg || $file == *.jpg ]] || continue
        shot=${label%.*}
        shot=${shot%_[0-9]*_*}
        sips -s format png $dir/attachments/$file --out $dir/$shot.png >/dev/null
      done
  fi
  rm -rf $dir/attachments $result
  if [[ $key == duo ]]; then
    close_duo "$name" || exit 1
  fi
  with_timeout 60 xcrun simctl status_bar "$udid" clear 2>/dev/null || true
  _sim_set_shutdown "$udid" || {
    print -u2 "store-shots: failed to shut down $name ($udid)"
    exit 1
  }

  # Frame each capture. The Duo's shots name the screen (<id>-<w>x<h>, in points): the inner
  # screen is the larger; its capture comes in the panel's portrait axes, so it turns a quarter
  # clockwise to the landscape the user sees (the outer screen is dark while the phone is open).
  rm -rf $out/framed/$key; mkdir -p $out/framed/$key
  jq -r '.shots[] | [.id, .headline] | @tsv' scripts/store-shots.json | while IFS=$'\t' read -r id headline; do
    src="" best=0
    for f in $dir/$id.png(N) $dir/$id-*.png(N); do
      w=$(sips -g pixelWidth $f | awk '/pixelWidth/ { print $2 }')
      h=$(sips -g pixelHeight $f | awk '/pixelHeight/ { print $2 }')
      if (( w * h > best )); then best=$(( w * h )); src=$f; fi
    done
    [[ -n $src ]] || continue
    if [[ $key == duo ]]; then
      w=$(sips -g pixelWidth $src | awk '/pixelWidth/ { print $2 }')
      h=$(sips -g pixelHeight $src | awk '/pixelHeight/ { print $2 }')
      if (( h > w )); then sips -r 90 $src --out $dir/$id-turned.png >/dev/null; src=$dir/$id-turned.png; fi
    fi
    swift scripts/store-frame.swift $src $out/framed/$key/$id.png $fw $fh "${headline//\\n/$nl}" $corner
  done
done
print "store shots: $out/framed ($( ls $out/framed/*/*.png 2>/dev/null | wc -l | tr -d ' ') framed)"
exit $failed
