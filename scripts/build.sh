#!/bin/zsh
# Generate the Xcode project and build the app for the simulator (Debug). No simulator needed.
# Then checks the compiler's list of the app's strings against the String Catalog.
# Usage: scripts/build.sh
# Output: build/sim (derived data), log in build/build.log.
# Only this Mac's own architecture (arm64 on Apple silicon): its simulators run nothing else, and
# the generic simulator destination would otherwise compile every file twice (arm64 and x86_64).
# Release, device and archive builds don't use this script and keep their architectures.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

xcodegen generate --quiet
mkdir -p build
if ! xcodebuild -project Plain.xcodeproj -scheme Plain -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim \
    ARCHS=$(uname -m) SWIFT_EMIT_LOC_STRINGS=YES build-for-testing > build/build.log 2>&1; then
  grep -E 'error:' build/build.log | sort -u | head -20 || true
  print -u2 "build failed; full log: build/build.log"
  exit 1
fi
grep -E '^/.*warning:' build/build.log | grep -v '/SourcePackages/' | sort -u || true
# The compiler's own list of the app's strings (SWIFT_EMIT_LOC_STRINGS): every one in the String
# Catalog with the exact format specifiers, which the static lint can only guess
# (docs/localization.md).
python3 scripts/l10n.py verify build/sim || { print -u2 "build: strings missing from Localization/Localizable.xcstrings"; exit 1; }
echo "build ok"
