#!/bin/zsh
# Makes the opening's shipped relief maps again (Packages/PlainKit/Sources/FeatureUI/Resources/SplashImprint)
# from the app's own code (`SplashImprintMap.make`), after the mark, the relief or the paper's grain changed.
# `SplashImprintTests` fails until this has run. A build: run it through the job queue (docs/testing.md).
set -euo pipefail
cd "$(dirname "$0")/../Packages/PlainKit"
out=$PWD/Sources/FeatureUI/Resources/SplashImprint
mkdir -p "$out"
PLAIN_WRITE_IMPRINT=$out swift test --filter 'SplashImprintTests/theShippedMapIsWhatTheCodeMakes' 2>&1 | grep -aE 'error|\[imprint\]|Test run'
# iOS's launch screen, from the maps just made (Plain/Assets.xcassets/LaunchMark.imageset).
PLAIN_WRITE_IMPRINT=$out swift test --filter 'SplashImprintTests/theLaunchScreensMarkIsTheImprint' 2>&1 | grep -aE 'error|Test run'
