#!/bin/zsh
# Sets up (or rebuilds) the Linux test box: x86sim, pinned, under ~/plain-linux-sim on the box.
# Run on this Mac; it drives the box and one test Mac over ssh. Safe to run again: done steps are
# skipped.
#
#   scripts/linux-sim/setup.sh
#
# Tests only (owner, 2026-12-16). Apple's license allows its simulators and Xcode's parts only on
# Apple computers; the owner chose to run tests there anyway, and nothing else. So the box gets no
# Apple ID, no signing key, no .p8, no certificate and no scripts/local.env: only x86sim, iOS's
# simulator runtime from Apple's public catalogue, and from a test Mac's Xcode the pieces x86sim's
# docs name (XCTest's platform frameworks, XcodeSystemResources.pkg). Its hub listens on
# 127.0.0.1 only and nothing starts at boot.
#
# Needs in scripts/local.env (main checkout): PLAIN_LINUX_HOST (the box's ssh host) and
# PLAIN_BUILD_HOSTS (the first test Mac gives Xcode's pieces). The box: x86-64 Linux, glibc 2.39+,
# unprivileged user namespaces, /opt, a systemd user manager with linger, btrfs or XFS for reflinks.
set -euo pipefail
source "${0:A:h}/../lib/common.zsh"

# Pinned. A new version is a deliberate change here, after its LIMITS/USAGE/CI/ARCHITECTURE docs
# were read again and the 3-of-3 comparison was run again.
X86SIM_VERSION=0.16.0
X86SIM_SHA256=a80cbe2b04270fb9a24de8a48ffdaffdc508e9465a01588fff093d6fd96f753e
RUNTIMES=(24B8117)          # iOS 27.2 (iPhone 17); 24B91016s is the iPhone Duo's, not used yet
POOL=6                      # phones (owner, 2026-12-16: 6; 8 left zram nearly full)

env_file=${PLAIN_REPO:-$HOME/plainbrowser}/scripts/local.env
[[ -f $env_file ]] && source $env_file
L=${PLAIN_LINUX_HOST:?set PLAIN_LINUX_HOST in scripts/local.env}
mac=${${${=PLAIN_BUILD_HOSTS:?set PLAIN_BUILD_HOSTS in scripts/local.env}[1]}#*=}
say() { print -r -- "setup: $*"; }

say "the box"
ssh $L 'uname -m; ldd --version | head -1; test -d /opt; unshare -r -m true && unshare -r -m -p -f --mount-proc true' >/dev/null \
  || { say "the box needs x86-64, glibc, /opt and unprivileged user namespaces (see the header)"; exit 1; }

say "x86sim $X86SIM_VERSION (pinned, sha256 checked)"
ssh $L bash -s -- $X86SIM_VERSION $X86SIM_SHA256 <<'EOF'
set -euo pipefail
v=$1 sum=$2 R=$HOME/plain-linux-sim
mkdir -p $R/ci $R/bin $R/data $R/cache $R/xdg/data $R/xdg/config $R/xdg/cache $R/platforms $R/applesim
cd $R/ci
img=x86sim-$v-x86_64.AppImage
if [ "$(cat appimage/usr/share/x86sim/VERSION 2>/dev/null)" != "$v" ]; then
  curl -fsSL --max-time 1800 -o $img.part https://github.com/x86sim/x86sim/releases/download/v$v/$img
  echo "$sum  $img.part" | sha256sum -c - >/dev/null || { echo "sha256 mismatch: refused"; rm -f $img.part; exit 1; }
  mv $img.part $img
  # Unpacked once and never run as an AppImage: without $APPIMAGE x86sim cannot update itself.
  rm -rf appimage squashfs-root
  chmod +x $img && ./$img --appimage-extract >/dev/null && mv squashfs-root appimage && chmod -x $img
fi
# Everything x86sim writes stays under ~/plain-linux-sim. mDNS off: it opened UDP 0.0.0.0:5353.
cat >$R/bin/x86sim <<'W'
#!/bin/sh
R=$HOME/plain-linux-sim
export X86SIM_DATA=$R/data X86SIM_CACHE=$R/cache X86SIM_LIMITS_CONFIG=$R/limits.env X86SIM_NO_AUTO_AOT=1
export X86SIM_APPLESIM=$R/applesim/parts X86SIM_DEVICEMODELS=$R/xdg/data/devicemodels X86SIM_OCR=$R/xdg/cache/ocr
export XDG_DATA_HOME=$R/xdg/data XDG_CONFIG_HOME=$R/xdg/config XDG_CACHE_HOME=$R/xdg/cache
export X86SIM_XCTEST_PLATFORMS=$R/platforms X86SIM_MDNS=0
exec "$R/ci/appimage/AppRun" x86sim "$@"
W
chmod +x $R/bin/x86sim
EOF

say "x86sim's own limits: at most $POOL phones, none boots below 12 GB free"
ssh $L "printf 'X86SIM_MAX_DEVICES=%s\nX86SIM_MIN_FREE_MEM=12G\n' $POOL >plain-linux-sim/limits.env"

say "XCTest's platform pieces and XcodeSystemResources.pkg from a test Mac's Xcode"
if ! ssh $L 'test -d plain-linux-sim/platforms/iPhoneSimulator.platform/Developer/Library/Frameworks/XCTest.framework'; then
  ssh $L 'mkdir -p plain-linux-sim/platforms/iPhoneSimulator.platform/Developer'
  ssh $mac 'cd "$(xcode-select -p)/Platforms/iPhoneSimulator.platform/Developer" && tar -cf - Library/Frameworks Library/PrivateFrameworks Library/Xcode usr/lib/libXCTestBundleInject.dylib usr/lib/libXCTestSwiftSupport.dylib usr/lib/lib_TestingInterop.dylib usr/lib/XCTest.swiftmodule' \
    | ssh $L 'tar -xf - -C plain-linux-sim/platforms/iPhoneSimulator.platform/Developer 2>/dev/null'
fi
if ! ssh $L 'test -d plain-linux-sim/applesim/parts'; then
  ssh $mac 'cat "$(xcode-select -p)/../Resources/Packages/XcodeSystemResources.pkg"' | ssh $L 'cat >plain-linux-sim/applesim/XcodeSystemResources.pkg'
  ssh $L 'plain-linux-sim/bin/x86sim ctl xip applesim plain-linux-sim/applesim/XcodeSystemResources.pkg >/dev/null'
fi

say "iOS runtimes from Apple's catalogue (about 8 GB each) and their pre-translated code"
for r in $RUNTIMES; do
  ssh $L "ls -d plain-linux-sim/data/runtimes/*-$r-arm64/RuntimeRoot >/dev/null 2>&1 || timeout 5400 plain-linux-sim/bin/x86sim runtime fetch $r"
done
ssh $L 'nice -n 15 timeout 7200 plain-linux-sim/bin/x86sim aot update >/dev/null'

# Tests read their fixtures by #filePath: the build's folder, /Users/<user>/plain-lanes/<lane> on a
# test Mac, /Users/<user>/<this worktree> on this Mac. Inside every phone /Users/<user> leads to
# ~/plain-linux-sim/home-view through a link in Darling's base image (the lower layer of every
# phone): its plain-lanes is the box's ~/plain-lanes, where jobs mirror a lane's sources; a local
# build's sources are copied under home-view itself. The box's real home is never in the view.
# Every test Mac may build a job's products, so each one's user gets the link.
# This Mac builds too (its own build slot), so its user gets the link as well.
mac_users=($(id -un))
for pair in ${=PLAIN_BUILD_HOSTS}; do mac_users+=($(ssh ${pair#*=} 'id -un')); done
say "the /Users/<user> links in Darling's base image (${(u)mac_users})"
ssh $L bash -s -- $X86SIM_VERSION ${(u)mac_users} <<'EOF'
set -euo pipefail
v=$1; shift
B=$HOME/plain-linux-sim/data/app/$v/darling/libexec/darling
[ -d "$B" ] || $HOME/plain-linux-sim/bin/x86sim aot setup check >/dev/null 2>&1 || true
[ -d "$B" ] || { echo "no Darling base image at $B"; exit 1; }
V=$HOME/plain-linux-sim/home-view
mkdir -p "$B/Users" "$V" "$HOME/plain-lanes"
ln -sfn "/Volumes/SystemRoot$HOME/plain-lanes" "$V/plain-lanes"
for u in "$@"; do ln -sfn "/Volumes/SystemRoot$V" "$B/Users/$u"; done
EOF

say "check"
ssh $L 'plain-linux-sim/bin/x86sim aot setup check >/tmp/plain-linux-check.$$ 2>&1; grep -E "^(ok|warn|fail)" /tmp/plain-linux-check.$$; ! grep -q "^fail" /tmp/plain-linux-check.$$; r=$?; rm -f /tmp/plain-linux-check.$$; exit $r' \
  || { say "x86sim's setup check failed"; exit 1; }
# Nothing of x86sim's may listen beyond 127.0.0.1 (jobs check again with the phones up).
if ssh $L 'ss -ltnupH 2>/dev/null | grep -E "x86sim|darling|mtlvk" | grep -v -E " 127\.0\.0\.1:"'; then
  say "a listener beyond 127.0.0.1: stop and fix before any job"; exit 1
fi
say "done. Phones are made by the first job (linux-1 .. linux-$POOL) and stop after 30 idle minutes."
