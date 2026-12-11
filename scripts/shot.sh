#!/bin/zsh
# Screenshot every active display of the device (the Duo has two) into build/shots/.
# Files: build/shots/<name>-<display name>.png. Inactive (dark) displays are skipped.
# A single-display iPhone (the 14 Pro) reports no `active` and no `uniqueId`: its backlight
# state says whether it is on, and its primary display is captured without a display id.
# The device comes from PLAIN_DEVICE or scripts/local.env.
# Usage: scripts/shot.sh <name>
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
require_device
NAME=${1:?usage: scripts/shot.sh <name>}

mkdir -p build/shots
displays=$(xcrun devicectl device info displays --device "$PLAIN_DEVICE" --timeout 30 -q -j - 2>/dev/null) || {
  print -u2 "error: the device is not reachable"; exit 2; }
count=0
while IFS=$'\t' read -r uid label active primary; do
  if [[ "$active" != true ]]; then
    echo "skipped $label (inactive)"
    continue
  fi
  # No unique id: only the primary display can be named, by leaving the id out.
  if [[ "$uid" == - && "$primary" != true ]]; then
    echo "skipped $label (no display id)"
    continue
  fi
  out=build/shots/$NAME-$label.png
  xcrun devicectl device capture screenshot --device "$PLAIN_DEVICE" --timeout 30 -q \
    ${${uid:#-}:+--display-unique-id} ${uid:#-} --destination "$out"
  echo "$out$([[ $primary == true ]] && echo " (primary)")"
  count=$((count + 1))
# Tabs are whitespace to `read`, so an empty field would shift the rest: a missing id reads "-".
done < <(jq -r '.result.displays[]
  | [(.uniqueId // "-"), (.name // "display"),
     (if .active == null then .backlightState == "activeOn" else .active end), (.primary == true)]
  | @tsv' <<<"$displays")
(( count > 0 )) || { print -u2 "error: no active display (is the device asleep?)"; exit 2; }
