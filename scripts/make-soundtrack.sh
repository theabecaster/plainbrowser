#!/bin/zsh
# Renders Plain's intro soundtrack into the Soundtrack module's resources, then checks it.
# usage: scripts/make-soundtrack.sh --soundfont /path/to/MuseScore_General.sf3 [--audition DIR]
# Needs FluidSynth (brew install fluid-synth) and the soundfont (MIT, never committed).
# See docs/research/intro-sound.md and scripts/soundtrack.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
xcrun -sdk macosx swiftc -O scripts/soundtrack.swift -o "$bin/soundtrack"
"$bin/soundtrack" render "$@"
