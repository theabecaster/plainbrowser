#!/bin/zsh
# Checks the shipped soundtrack files: lengths, clipping, loop seams, loudness, true peak, size.
# usage: scripts/check-soundtrack.sh   (no samples needed)
# See scripts/soundtrack.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
xcrun -sdk macosx swiftc -O scripts/soundtrack.swift -o "$bin/soundtrack"
"$bin/soundtrack" check "$@"
