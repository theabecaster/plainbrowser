#!/bin/zsh
# Used by .github/workflows/ci.yml after scripts/test.sh: shows build/test/summary.txt in the job's
# summary page, and turns its FLAKY and FAIL lines into annotations, so a test that failed and then
# passed alone is seen on the run's page, never silently green (docs/testing.md, "Flaky tests").
#
#   scripts/lib/ci-report.zsh <title>
#
# Prints nothing secret: summary.txt holds test ids, counts and paths in the runner's checkout.
set -u
title=${1:-tests}
summary=build/test/summary.txt
[[ -f $summary ]] || { print "ci-report: no $summary (test.sh stopped before its first step)"; exit 0; }
cat $summary
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  { print "### $title"; print; print '```'; cat $summary; print '```'; } >> $GITHUB_STEP_SUMMARY
fi
# Each flaky test as one line ci.sh finds in the run's log and adds to build/flaky.log.
[[ -f build/test/flaky.txt ]] && sed 's/^/flaky-id: /' build/test/flaky.txt
# An annotation is one line: the step line, then its test ids (the indented lines after it).
awk -v title="$title" '
  function flush() { if (kind != "") printf "::%s title=%s::%s%s\n", kind, title, head, ids; kind = "" }
  /^FLAKY / { flush(); kind = "warning"; head = $0; ids = ""; next }
  /^FAIL /  { flush(); kind = "error"; head = $0; ids = ""; next }
  /^  /     { if (kind != "") { sub(/^ +/, ""); ids = ids "%0A  " $0 }; next }
            { flush() }
  END       { flush() }
' $summary
exit 0
