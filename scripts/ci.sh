#!/bin/zsh
# Runs this checkout's committed state on GitHub's hosted runners (.github/workflows/ci.yml) and
# waits for the result: swift test, the Smoke plan sharded over several runners on the iPhone Duo
# and iPhone 17 simulators, and, when asked, matrix rows (one runner each). Free (public
# repository, standard runners). A run that passed is deleted afterwards with its ci branch
# (--keep keeps them). A run that did not pass (failed, cancelled, interrupted, or its result
# unknown) is kept, so its logs can be read: the last lines give its URL and the commands that
# delete it and its branch. The branch is the lane's: its next ci.sh run replaces it; the run stays.
#
#   scripts/ci.sh [--tests '<PlainUITests/Class[/test]> ...'] [--shards 1-4] [--devices duo,17]
#                 [--matrix none|quick|full] [--rows <id,id>] [--matrix-tests '<test> ...'] [--lang es|double]
#                 [--no-unit] [--no-smoke] [--package-ios] [--server] [--out <dir>] [--keep]
#
#   --tests         only these tests (on each device) instead of the whole Smoke plan
#   --shards        Smoke runners per device (default 3; ignored with --tests)
#   --matrix        scripts/matrix.sh rows on hosted runners: the Duo's inner rows use the
#                   resizable window (no Device Hub there). Shots and sheets land in --out
#                   (default build/ci-matrix), made here (ImageMagick).
#   --lang          the matrix rows in this language (scripts/matrix.sh --lang: es or double)
#   --no-smoke      skip the Smoke plan (e.g. a matrix-only run)
#   --package-ios   also the PlainKit tests on an iOS simulator (dev's own push runs them)
#   --server        also go vet and the server's tests (server/scripts/test.sh, throwaway Postgres)
#
# What goes up: one commit with no parents (this checkout's HEAD tree, uncommitted changes NOT
# included, plus .github/ci-request.json), by "Plain CI", pushed to ci/<lane> (PLAIN_LANE or the
# folder name). Nothing else: no history, no local.env, no signing config, no machine names.
# The repository is public, and so are the run's logs and artifacts while they exist.
# PLAIN_CI_POLL=<s>: how often to look at the run (default 30). GitHub's API allows 5,000 calls an
# hour for every lane together: long runs use 600.
# Exit status: 0 when every job passed.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

tests="" shards=3 devices="duo,17" matrix=none rows="" matrix_tests="" unit=true smoke=1 package_ios=false server=false lang="" out=build/ci-matrix keep=0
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
    --server) server=true ;;
    --lang) lang=$2; shift ;;
    --out) out=$2; shift ;;
    --keep) keep=1 ;;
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
  --arg matrix $matrix --arg rows "$rows" --arg mt "$matrix_tests" --argjson unit $unit --argjson pkg $package_ios --argjson server $server --arg lang "$lang" '
  {tests: ($tests | split(" ") | map(select(length > 0))), shards: $shards, devices: $devices,
   matrix: $matrix, rows: $rows, matrixTests: ($mt | split(" ") | map(select(length > 0))), unit: $unit, packageIOS: $pkg, server: $server, lang: $lang}')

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
pushed=0 passed=0
cleanup_remote() {
  (( ! pushed )) && return 0
  if (( ! passed )); then
    # Not deleted: a failure's logs are the only record of its cause. An interrupted run still
    # going is cancelled (it would hold the runners for nothing), and kept too; with --keep it
    # goes on.
    [[ -n ${run:-} ]] || run=$(find_run 6 || true)
    if (( ! keep )) && [[ -n $run && $(gh run view $run -R $repo --json status -q .status 2>/dev/null) != completed ]]; then
      gh run cancel $run -R $repo >/dev/null 2>&1 || true
    fi
    if [[ -n $run ]]; then
      print -u2 "ci: the run did not pass; kept: https://github.com/$repo/actions/runs/$run"
      print -u2 "ci: when done with it: gh run delete $run -R $repo; git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
    else
      print -u2 "ci: no run found for ${commit:0:10}; kept $branch (check: gh run list -R $repo --branch $branch)"
    fi
    return 0
  fi
  (( keep )) && return 0
  # Only while the branch is still this run's commit: a newer scripts/ci.sh for the lane keeps its own.
  git push -q --force-with-lease="refs/heads/${branch}:${commit}" origin ":refs/heads/${branch}" 2>/dev/null || true
  local left
  if ! left=$(git ls-remote origin "refs/heads/${branch}" 2>/dev/null); then
    print -u2 "ci: could not check that $branch is gone; check: git ls-remote origin refs/heads/$branch"
  elif [[ ${left%%[[:space:]]*} == $commit ]]; then
    print -u2 "ci: could not delete $branch; delete it with: git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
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
gh run watch $run -R $repo --interval ${PLAIN_CI_POLL:-30} --exit-status >/dev/null 2>&1 || rc=$?
# Passed = the watch said so and GitHub's own record agrees; anything else is a failure here too.
# The run is deleted only once its results are here too (passed is set at the very end).
run_ok=0
if [[ $rc == 0 && $(gh run view $run -R $repo --json conclusion -q .conclusion 2>/dev/null) == success ]]; then run_ok=1
elif (( rc == 0 )); then print -u2 "ci: could not confirm that run $run passed; treating it as not passed"; rc=1; fi
gh run view $run -R $repo --json jobs -q '.jobs[] | "\(.conclusion // .status)\t\(.name)\t\((((.completedAt | fromdateiso8601) - (.startedAt | fromdateiso8601)) / 60 | floor)) min"' 2>/dev/null \
  | column -t -s $'\t' || true
# Each Smoke job's summary and slowest tests.
gh run view $run -R $repo --log 2>/dev/null \
  | grep -E $'^smoke [^\t]*\t[^\t]*\t.*(Passed: |Failed: |[0-9]+s Failed )' \
  | sed -E $'s/\t[^\t]*\t[0-9TZ:.-]+ /: /' | head -80 || true
# What did not pass there (failed, timed out, or never ran): the hosted runners are slow (3 cores)
# and nothing is retried, so confirm these on a test Mac before treating them as failures.
reruns=$(gh run view $run -R $repo --log 2>/dev/null \
  | awk -F'\t' '$1 ~ /^smoke / && match($3, /^[0-9TZ:.-]+ rerun: -only-testing:[A-Za-z0-9_\/]+$/) { sub(/^[0-9TZ:.-]+ rerun: /, "", $3); print $1 "\t" $3 }' \
  | sort -u) || reruns=""
if [[ -n $reruns ]]; then
  print "ci: did not pass on the hosted runners; rerun these on a test Mac (per device):"
  print -r -- $reruns | awk -F'\t' '{ d = $1; sub(/^smoke /, "", d); sub(/ .*/, "", d); a[d] = a[d] " " $2 } END { for (d in a) print "  " d ":" a[d] }'
fi

if [[ $(jq -r .matrix <<<$request) != none ]]; then
  rm -rf $out $tmp/dl
  mkdir -p $out
  if gh run download $run -R $repo -D $tmp/dl >/dev/null 2>&1 && got=($tmp/dl/matrix-*(N/)) && (( ${#got} )); then
    for d in $got; do
      cp -R $d/. $out/
      [[ -f $d/summary.txt ]] && cat $d/summary.txt >> $tmp/summary.txt
    done
    [[ -f $tmp/summary.txt ]] && mv $tmp/summary.txt $out/summary.txt
    # The results are here only with their contact sheets: without them the run is kept.
    sheets=()
    scripts/matrix.sh --sheets-only --out $out && sheets=($out/sheets/*.png(N))
    if (( ${#sheets} == 0 )); then
      print -u2 "ci: could not make the contact sheets here; the run is kept"
      run_ok=0; (( rc )) || rc=1
    fi
    print "ci: matrix results in $out"
  else
    print -u2 "ci: could not download the matrix rows (or there were none); the run is kept"
    run_ok=0; (( rc )) || rc=1
  fi
fi
passed=$run_ok
exit $rc
