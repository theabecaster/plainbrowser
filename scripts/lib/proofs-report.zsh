#!/bin/zsh
# The unattended proofs' report (scripts/proofs-duo.sh run-all): from <out>/proofs.xcresult and
# the results pulled to <out>/results, writes <out>/shots/ (each attached screenshot),
# <out>/tests.json (each driver's outcome) and <out>/summary.md (§14's conditions, pass or fail),
# and prints the summary.
# Usage: scripts/lib/proofs-report.zsh <out>
set -euo pipefail
out=${1:?usage: proofs-report.zsh <out>}
mkdir -p $out/shots $out/results
xcrun xcresulttool export attachments --path $out/proofs.xcresult --output-path $out/shots > /dev/null 2>&1 \
  || print -u2 "warning: no screenshots exported"
xcrun xcresulttool get test-results tests --path $out/proofs.xcresult > $out/tests.json 2>/dev/null \
  || print -r -- '{}' > $out/tests.json
/usr/bin/python3 -I "${0:A:h}/proofs-summary.py" $out > $out/summary.md
cat $out/summary.md
