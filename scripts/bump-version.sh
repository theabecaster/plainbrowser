#!/bin/zsh
# Raises the app's version by one patch step in project.yml (0.1.4 -> 0.1.5) and prints the new one.
# Every TestFlight release runs it once on dev, before the merge to main (owner, 2026-12-07:
# TestFlight builds go up 0.1.previous + 1). The App Store version is set by hand.
set -euo pipefail
cd ${0:A:h}/..
cur=$(sed -n 's/^ *MARKETING_VERSION: "\([0-9]*\.[0-9]*\.[0-9]*\)"$/\1/p' project.yml)
[[ -n $cur ]] || { print -u2 "bump-version: no MARKETING_VERSION x.y.z in project.yml"; exit 1; }
new=${cur%.*}.$(( ${cur##*.} + 1 ))
sed -i '' "s/^\( *MARKETING_VERSION: \)\"$cur\"$/\1\"$new\"/" project.yml
print $new
