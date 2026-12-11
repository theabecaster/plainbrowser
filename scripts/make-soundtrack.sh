#!/bin/zsh
# Renders Plain's intro soundtrack into the Soundtrack module's resources, then checks it.
# usage: scripts/make-soundtrack.sh --samples DIR [--audition DIR]
# DIR is what scripts/soundtrack-samples.sh made: the sample libraries and sfizz (never committed).
# See docs/research/intro-sound.md and scripts/soundtrack.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
xcrun -sdk macosx swiftc -O scripts/soundtrack.swift -o "$bin/soundtrack"
"$bin/soundtrack" render "$@"
