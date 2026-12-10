#!/bin/zsh
# Runs this checkout's committed state on GitHub's hosted runners (.github/workflows/ci.yml) and
# waits for the result: swift test, the Smoke plan sharded over several runners on the iPhone Duo
# and iPhone 17 simulators, and, when asked, matrix rows (one runner each). Free (public
# repository, standard runners), and nothing is left behind: the ci branch and the run are
# deleted afterwards (--keep keeps them). A run that did not pass is saved first, logs, failing
# tests and artifacts, to build/ci-runs/<lane>-<run>/ (the path is printed); if that fails, the
# run is kept.
#
#   scripts/ci.sh [--tests '<PlainUITests/Class[/test]> ...'] [--shards 1-4] [--devices duo,17]
#                 [--matrix none|quick|full] [--rows <id,id>] [--matrix-tests '<test> ...']
#                 [--no-unit] [--no-smoke] [--package-ios] [--out <dir>] [--keep]
#   scripts/ci.sh --tier2 [--keep]
#
#   --tier2         exactly what a push to dev runs (tier 2 on the runners: swift test, the package
#                   tests on an iPhone 17 simulator, the Check plan on the iPhone 17, the server):
#                   the overflow for a test Mac's queue (docs/testing.md, "CI"). Other options
#                   are ignored.
#   --tests         only these tests (on each device) instead of the whole Smoke plan
#   --shards        Smoke runners per device (default 3; ignored with --tests)
#   --matrix        scripts/matrix.sh rows on hosted runners: the Duo's inner rows use the
#                   resizable window (no Device Hub there). Shots and sheets land in --out
#                   (default build/ci-matrix), made here (ImageMagick).
#   --no-smoke      skip the Smoke plan (e.g. a matrix-only run)
#   --package-ios   also the PlainKit tests on an iOS simulator (dev's own push runs them)
#
# What goes up: one commit with no parents (this checkout's HEAD tree, uncommitted changes NOT
# included, plus .github/ci-request.json), by "Plain CI", pushed to ci/<lane> (PLAIN_LANE or the
# folder name). Nothing else: no history, no local.env, no signing config, no machine names.
# The repository is public, and so are the run's logs and artifacts while they exist.
# Exit status: 0 when every job passed.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

tier2=0 tests="" shards=3 devices="duo,17" matrix=none rows="" matrix_tests="" unit=true smoke=1 package_ios=false out=build/ci-matrix keep=0
while (( $# )); do
  case $1 in
    --tests) tests=$2; shift ;;
    --shards) shards=$2; shift ;;
    --devices) devices=$2; shift ;;
    --matrix) matrix=$2; shift ;;
    --rows) rows=$2; shift ;;
    --matrix-tests) matrix_tests=$2; shift ;;
    --no-unit) unit=false ;;
    --no-smoke) smoke=0 ;;
    --package-ios) package_ios=true ;;
    --out) out=$2; shift ;;
    --keep) keep=1 ;;
    --tier2) tier2=1 ;;
    -h|--help) sed -n '2,30p' $0; exit 0 ;;
    *) print -u2 "unknown argument: $1 (see --help)"; exit 1 ;;
  esac
  shift
done
out=${out:A}
lane=${PLAIN_LANE:-${ROOT:t}}
[[ $lane =~ '^[A-Za-z0-9._-]+$' ]] || { print -u2 "PLAIN_LANE must be letters, digits, . _ -"; exit 1; }
branch=ci/$lane
git diff --quiet HEAD -- && git diff --cached --quiet HEAD -- \
  || print -u2 "ci: uncommitted changes are not included (only HEAD's tree goes up)"

devices_json=$(print -r -- ${(s:,:)devices} | tr ' ' '\n' | jq -R . | jq -sc 'map(select(length > 0))')
(( smoke )) || devices_json='[]'
request=$(jq -n --arg tests "$tests" --argjson shards $shards --argjson devices "$devices_json" \
  --arg matrix $matrix --arg rows "$rows" --arg mt "$matrix_tests" --argjson unit $unit --argjson pkg $package_ios '
  {tests: ($tests | split(" ") | map(select(length > 0))), shards: $shards, devices: $devices,
   matrix: $matrix, rows: $rows, matrixTests: ($mt | split(" ") | map(select(length > 0))), unit: $unit, packageIOS: $pkg}')
(( tier2 )) && request='{"tier": 2}'

# A parentless commit of HEAD's tree plus the request, in a throwaway index (the checkout, its
# index and its branches are untouched).
tmp=$(mktemp -d)
trap 'rm -rf $tmp' EXIT
export GIT_INDEX_FILE=$tmp/index
git read-tree HEAD
blob=$(print -r -- $request | git hash-object -w --stdin)
git update-index --add --cacheinfo 100644,$blob,.github/ci-request.json
tree=$(git write-tree)
unset GIT_INDEX_FILE
commit=$(GIT_AUTHOR_NAME="Plain CI" GIT_AUTHOR_EMAIL=ci@plain.invalid GIT_COMMITTER_NAME="Plain CI" \
  GIT_COMMITTER_EMAIL=ci@plain.invalid git commit-tree $tree -m "ci: $lane")

repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
# This run's id: the run for this commit (it can appear a few seconds after the push).
find_run() {
  local i id
  for i in {1..${1:-60}}; do
    id=$(gh run list -R $repo --branch $branch --json databaseId,headSha \
      -q "[.[] | select(.headSha == \"$commit\")][0].databaseId // empty" 2>/dev/null)
    [[ -n $id ]] && { print -r -- $id; return 0; }
    sleep 5
  done
  return 1
}
pushed=0
# A run that did not pass is never deleted unsaved: its failed jobs' logs, the failing tests and
# their lines, the job table and its artifacts go to build/ci-runs/<lane>-<run>/ first. Fails
# (and the run stays) when the logs could not be saved.
save_run() {
  local dir=$ROOT/build/ci-runs/$lane-$run
  rm -rf $dir && mkdir -p $dir || return 1
  gh run view $run -R $repo --log-failed > $dir/failed.log 2>/dev/null || true
  # A cancelled run has no failed step: then its whole log.
  [[ -s $dir/failed.log ]] || gh run view $run -R $repo --log > $dir/failed.log 2>/dev/null || true
  [[ -s $dir/failed.log ]] || return 1
  gh run view $run -R $repo --json jobs -q '.jobs[] | "\(.conclusion // .status)\t\(.name)"' > $dir/jobs.txt 2>/dev/null || true
  # The failing tests and where: Swift Testing's and XCTest's failure lines, the compiler's
  # errors, test.sh's summary lines and the rerun ids.
  grep -E $'\t[0-9TZ:.-]+ .*(error:|✘|(PASS|FLAKY|FAIL) |  [A-Za-z]+Tests/|[0-9]+s Failed |rerun: |##\\[error\\])' \
    $dir/failed.log | grep -vF '[36;1m' | sed -E $'s/^([^\t]*)\t[^\t]*\t[0-9TZ:.-]+ /\\1: /' \
    | awk '!seen[$0]++' > $dir/failures.txt || true
  gh run download $run -R $repo -D $dir/artifacts >/dev/null 2>&1 || print -u2 "ci: run $run kept no artifacts"
  print -u2 "ci: run $run did not pass; saved its logs to $dir (failures.txt first)"
}
cleanup_remote() {
  (( keep || ! pushed )) && return 0
  # Only while the branch is still this run's commit: a newer scripts/ci.sh for the lane keeps its own.
  git push -q --force-with-lease="refs/heads/${branch}:${commit}" origin ":refs/heads/${branch}" 2>/dev/null || true
  local left
  if ! left=$(git ls-remote origin "refs/heads/${branch}" 2>/dev/null); then
    print -u2 "ci: could not check that $branch is gone; check: git ls-remote origin refs/heads/$branch"
  elif [[ ${left%%[[:space:]]*} == $commit ]]; then
    print -u2 "ci: could not delete $branch; delete it with: git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
  fi
  # Interrupted before the run was found: look for it once more.
  [[ -n ${run:-} ]] || run=$(find_run 6 || true)
  if [[ -z $run ]]; then
    print -u2 "ci: no run found for ${commit:0:10} to clean up; check: gh run list -R $repo --branch $branch"
    return 0
  fi
  # A run still going (ci.sh interrupted) can't be deleted: cancel it and wait for it to stop.
  if [[ $(gh run view $run -R $repo --json status -q .status 2>/dev/null) != completed ]]; then
    gh run cancel $run -R $repo >/dev/null 2>&1 || true
    for i in {1..30}; do
      [[ $(gh run view $run -R $repo --json status -q .status 2>/dev/null) == completed ]] && break
      sleep 10
    done
  fi
  if [[ $(gh run view $run -R $repo --json conclusion -q .conclusion 2>/dev/null) != success ]] && ! save_run; then
    print -u2 "ci: kept run $run: its logs could not be saved (https://github.com/$repo/actions/runs/$run)"
    return 0
  fi
  gh run delete $run -R $repo >/dev/null 2>&1 \
    || print -u2 "ci: could not delete run $run; delete it with: gh run delete $run -R $repo"
}
trap 'cleanup_remote; rm -rf $tmp' EXIT
trap 'exit 130' INT TERM

run=""
pushed=1
git push -q -f origin "${commit}:refs/heads/${branch}"
print "ci: pushed $branch (${commit:0:10}); waiting for the run"
run=$(find_run 60) || { print -u2 "ci: no run started for $branch"; exit 1; }
print "ci: run https://github.com/$repo/actions/runs/$run"
rc=0
gh run watch $run -R $repo --interval 30 --exit-status >/dev/null 2>&1 || rc=$?
gh run view $run -R $repo --json jobs -q '.jobs[] | "\(.conclusion // .status)\t\(.name)\t\((((.completedAt | fromdateiso8601) - (.startedAt | fromdateiso8601)) / 60 | floor)) min"' 2>/dev/null \
  | column -t -s $'\t' || true
# Each test job's scripts/test.sh summary lines (PASS, FLAKY, FAIL and their test ids), and the
# Smoke jobs' failed tests.
gh run view $run -R $repo --log 2>/dev/null \
  | grep -E $'^[^\t]*\t[^\t]*\t[0-9TZ:.-]+ ((PASS|FLAKY|FAIL) |  [A-Za-z]+Tests/|[0-9]+s Failed )' \
  | sed -E $'s/\t[^\t]*\t[0-9TZ:.-]+ /: /' | awk '!seen[$0]++' | head -80 || true
# What did not pass there (failed twice, timed out, or never ran): the hosted runners are slow
# (3 cores), so confirm these on a test Mac before treating them as failures.
reruns=$(gh run view $run -R $repo --log 2>/dev/null \
  | awk -F'\t' '$1 ~ /^smoke / && match($3, /^[0-9TZ:.-]+ rerun: -only-testing:[A-Za-z0-9_\/]+$/) { sub(/^[0-9TZ:.-]+ rerun: /, "", $3); print $1 "\t" $3 }' \
  | sort -u) || reruns=""
if [[ -n $reruns ]]; then
  print "ci: did not pass on the hosted runners; rerun these on a test Mac (per device):"
  print -r -- $reruns | awk -F'\t' '{ d = $1; sub(/^smoke /, "", d); sub(/ .*/, "", d); a[d] = a[d] " " $2 } END { for (d in a) print "  " d ":" a[d] }'
fi

if [[ $(jq -r '.matrix // "none"' <<<$request) != none ]]; then
  rm -rf $out $tmp/dl
  mkdir -p $out
  if gh run download $run -R $repo -D $tmp/dl >/dev/null 2>&1; then
    for d in $tmp/dl/matrix-*(N/); do
      cp -R $d/. $out/
      [[ -f $d/summary.txt ]] && cat $d/summary.txt >> $tmp/summary.txt
    done
    [[ -f $tmp/summary.txt ]] && mv $tmp/summary.txt $out/summary.txt
    scripts/matrix.sh --sheets-only --out $out || true
    print "ci: matrix results in $out"
  else
    print -u2 "ci: could not download the matrix rows"
  fi
fi
exit $rc
