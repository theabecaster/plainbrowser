#!/bin/zsh
# Runs this checkout's committed state on GitHub's hosted runners (.github/workflows/ci.yml) and
# waits for the result: swift test, the Smoke plan sharded over several runners on the iPhone Duo
# and iPhone 17 simulators, and, when asked, matrix rows (one runner each). Free (public
# repository, standard runners). A run that passed is deleted afterwards with its ci branch
# (--keep keeps them); one that passed with a flaky test is saved first, and kept if that fails.
# A run that did not pass (failed, cancelled, interrupted, or its result unknown) is kept, so its
# logs can be read: the last lines give its URL and the commands that delete it and its branch.
# The branch is the lane's: its next ci.sh run replaces it; the run stays. Any run that did not
# pass or had a flaky test is also saved here, logs, failing tests and artifacts, to
# build/ci-runs/<lane>-<run>/ (the path is printed). Flaky tests are added to build/flaky.log,
# as check.sh does.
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
# The run is looked at once every PLAIN_CI_POLL seconds (default 600, at least 30): the GitHub API
# limit is shared by every lane.
# Exit status: 0 when every job passed.
set -euo pipefail
# zselect: pauses an interrupt ends at once (an external sleep holds the trap); EPOCHSECONDS.
zmodload zsh/datetime zsh/zselect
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
    -h|--help) sed -n '2,37p' $0; exit 0 ;;
    *) print -u2 "unknown argument: $1 (see --help)"; exit 1 ;;
  esac
  shift
done
out=${out:A}
lane=${PLAIN_LANE:-${ROOT:t}}
# Lowercase: GitHub's concurrency groups ignore case, so Foo and foo would cancel each other's runs.
[[ $lane =~ '^[a-z0-9._-]+$' ]] || { print -u2 "PLAIN_LANE must be lowercase letters, digits, . _ -"; exit 1; }
branch=ci/$lane
# Checked before anything goes up: a bad value found later would end the script and so cancel the run.
poll=${PLAIN_CI_POLL:-600}
[[ $poll == <-> ]] && (( poll >= 30 )) \
  || { print -u2 "ci: PLAIN_CI_POLL must be a whole number of seconds, 30 or more"; exit 2; }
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
# The commit tested, read once: flaky tests and --tier2's verdict are logged against it even if
# HEAD moves meanwhile.
source_sha=$(git rev-parse HEAD)
source_tree=$(git rev-parse "$source_sha^{tree}")
source_commit=${source_sha:0:9}
git read-tree $source_tree
blob=$(print -r -- $request | git hash-object -w --stdin)
git update-index --add --cacheinfo 100644,$blob,.github/ci-request.json
tree=$(git write-tree)
unset GIT_INDEX_FILE
commit=$(GIT_AUTHOR_NAME="Plain CI" GIT_AUTHOR_EMAIL=ci@plain.invalid GIT_COMMITTER_NAME="Plain CI" \
  GIT_COMMITTER_EMAIL=ci@plain.invalid git commit-tree $tree -m "ci: $lane $EPOCHREALTIME $$")

repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
# This run's id, into `run`: the run for this commit (it can appear a few seconds after the
# push). It runs in this shell, not a $(...) subshell, so an interrupt also ends its lookups.
find_run() {
  local i id
  for i in {1..${1:-60}}; do
    # The push's own run of CI: a run dispatched by hand on the branch has the same commit.
    # Filtered by commit on GitHub's side: a list cut at its first 20 runs could miss it.
    id=$(gh run list -R $repo --branch $branch --event push --workflow ci.yml --commit $commit --json databaseId,headSha \
      -q "[.[] | select(.headSha == \"$commit\")][0].databaseId // empty" 2>/dev/null) || id=""
    [[ -n $id ]] && { run=$id; return 0; }
    zselect -t 500 || true
  done
  return 1
}
pushed=0
# Attempt 1's whole log, every job's, as "<job>\t-\t<time> <line>" (the shape of
# `gh run view --log`, which this replaces: it skips a step's log it can't fetch and still
# succeeds, which hid flaky-id lines). Each job's log comes whole from the API; one that can't be
# fetched fails this, and every caller then keeps the run (a skipped job has none and is left
# out). Read once into $tmp/run.log.
run_log() {
  if [[ ! -s $tmp/run.log ]]; then
    local jobs id name part=$tmp/run.log.part
    jobs=$(gh api "repos/$repo/actions/runs/$run/attempts/1/jobs?per_page=100" --paginate \
      -q '.jobs[] | select(.conclusion != "skipped") | "\(.id)\t\(.name)"' 2>/dev/null) && [[ -n $jobs ]] || return 1
    : > $part || return 1
    while IFS=$'\t' read -r id name; do
      gh api --allow-escape-sequences "repos/$repo/actions/jobs/$id/logs" 2>/dev/null > $tmp/job.log || return 1
      [[ -s $tmp/job.log ]] || return 1
      awk -v j="$name" '{ sub(/\r$/, ""); print j "\t-\t" $0 }' $tmp/job.log >> $part || return 1
    done <<< $jobs
    mv $part $tmp/run.log || return 1
  fi
  cat $tmp/run.log
}
# A run that did not pass, or passed with a flaky test, is never deleted unsaved: its failed steps'
# logs and its whole log, the failing and flaky tests and their lines, the job table and
# every artifact go to build/ci-runs/<lane>-<run>/ first. Fails (and the run stays) when any of
# them could not be saved; the folder appears only once all of them are.
save_run() {
  local dir=$ROOT/build/ci-runs/$lane-$run part name
  part=$dir.partial
  rm -rf $part && mkdir -p $part/artifacts || return 1
  # The failed steps' logs (none in a cancelled run, or a flaky one that passed), and the whole
  # log, where every job's summary is, the flaky ones that passed included.
  gh run view $run -R $repo --attempt 1 --log-failed > $part/failed.log 2>/dev/null || return 1
  run_log > $part/run.log || return 1
  [[ -s $part/run.log ]] || return 1
  gh run view $run -R $repo --attempt 1 --json jobs -q '.jobs[] | "\(.conclusion // .status)\t\(.name)"' > $part/jobs.txt 2>/dev/null \
    || return 1
  # The failing and flaky tests and where: Swift Testing's and XCTest's failure lines, the
  # compiler's errors, test.sh's summary lines and the rerun ids.
  # grep's 1 is "no such line", which is fine; 2 is an error, and then nothing is saved.
  { grep -E $'\t[0-9TZ:.-]+ .*(error:|✘|(PASS|FLAKY|FAIL) |  [A-Za-z]+Tests/|[0-9]+s Failed |rerun: |##\\[error\\])' \
      $part/run.log; (( $? <= 1 )); } > $part/failures.raw || return 1
  { grep -vF '[36;1m' $part/failures.raw; (( $? <= 1 )); } | sed -E $'s/^([^\t]*)\t[^\t]*\t[0-9TZ:.-]+ /\\1: /' \
    | awk '!seen[$0]++' > $part/failures.txt || return 1
  rm -f $part/failures.raw
  # Every artifact the run lists, each by its name: an empty list is fine; one expired (past
  # its retention) or a failed download is not.
  local names expired
  expired=$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" --paginate \
    -q '.artifacts[] | select(.expired) | .name' 2>/dev/null) || return 1
  [[ -z $expired ]] || { print -u2 "ci: run $run's artifacts expired: ${(f)expired}"; return 1; }
  names=$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" --paginate \
    -q '.artifacts[] | .name' 2>/dev/null) || return 1
  for name in ${(f)names}; do
    gh run download $run -R $repo -n $name -D $part/artifacts/$name >/dev/null 2>&1 || return 1
  done
  # A test job that did not pass after its test step started uploads its results (Keep the
  # failure's results): a result bundle (its Info.plist) for the package and UI tests, the logs
  # for swift test, a screenshot for a matrix row. One missing (the job ran out of time, was cancelled or lost its
  # runner first) keeps the run, whose page may still say why.
  local job started want found missing=()
  gh run view $run -R $repo --attempt 1 --json jobs -q '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out"
      or .conclusion == "cancelled") | "\(.name)\t\([.steps[] | select((.name == "swift test (PlainKit)"
      or .name == "PlainKit tests on an iOS simulator" or .name == "Smoke" or .name == "Matrix row")
      and .conclusion != "skipped" and .status != "pending" and .status != "queued")] | length)"' \
    > $part/tested.txt 2>/dev/null || return 1
  # A job that logged a flaky test (flaky-id:) or a warm-up retry (ci-save:) uploads its own
  # results too, passed or not: its result bundle (swift test: its logs) for a flaky test, its
  # warm-up logs for a retry. Another job's artifact does not stand in for it.
  awk -F'\t' 'match($3, /^[0-9TZ:.-]+ (flaky-id|ci-save): /) { print $1 "\t" ($3 ~ /^[0-9TZ:.-]+ flaky-id: / ? "flaky" : "warm") }' \
    $part/run.log | sort -u > $part/flagged.txt || return 1
  local kind
  while IFS=$'\t' read -r job kind; do
    [[ $kind == warm || $kind == flaky ]] || { (( kind )) || continue; kind=failed; }
    case $job in
      unit|package-ios) want=$job ;;
      smoke\ *) want=${${(s: :)job}[4]}-${${(s: :)job}[2]}-${${${(s: :)job}[3]}%%/*} ;;
      matrix\ *) want=matrix-${job#matrix } ;;
      *) continue ;;
    esac
    # Attempt 1's own upload (ci.yml names each artifact with its attempt): a rerun's does not count.
    want=$want-a1
    if [[ $kind == warm ]]; then
      found=($part/artifacts/$want/**/warm-*.log(N.))
    else
      case $want in
        unit-a1) found=($part/artifacts/$want/**/*(N.)) ;;
        matrix-*) found=($part/artifacts/$want/**/*.png(N.)) ;;
        *) found=($part/artifacts/$want/**/*.xcresult/Info.plist(N.)) ;;
      esac
    fi
    (( $#found )) || missing+="$want($kind)"
  done < <(cat $part/tested.txt $part/flagged.txt)
  rm -f $part/tested.txt $part/flagged.txt
  (( ! $#missing )) || { print -u2 "ci: run $run has no results for: $missing"; return 1; }
  rm -rf $dir && mv $part $dir || return 1
  print -u2 "ci: saved run $run's logs and artifacts to $dir (failures.txt first)"
}
# The run's flaky tests (ci-report.zsh's "flaky-id:" lines), added to build/flaky.log as check.sh
# does: time, lane, the local commit, plan and test. Sets flaky_count to how many, plus one when
# the run asks to be saved ("ci-save:" lines, printed); fails when the log could not be read or
# parsed, or flaky.log not written (the run is then kept). A variable, not printed for $(...): a
# failure inside a command substitution in the EXIT trap could read as success.
note_flaky() {
  local log ids
  log=$(run_log) || return 1
  [[ -n $log ]] || return 1
  ids=$(print -r -- $log | awk -F'\t' 'match($3, /^[0-9TZ:.-]+ flaky-id: /) { sub(/^[0-9TZ:.-]+ flaky-id: /, "", $3); print $3 }' \
    | sort -u) || return 1
  if [[ -n $ids ]]; then
    mkdir -p $ROOT/build || return 1
    print -r -- $ids | sed "s/^/$(date +%Y-%m-%dT%H:%M) $lane $source_commit /" >> $ROOT/build/flaky.log \
      || return 1
    print -u2 "ci: flaky on the hosted runners (added to build/flaky.log):"
    print -r -- $ids | sed 's/^/  /' >&2
  fi
  flaky_ids=$ids
  local -a list=(${(f)ids})
  # A "ci-save:" line (a warm-up that needed another try, or failed) counts too: the run is saved.
  local saves
  saves=$(print -r -- $log | awk -F'\t' 'match($3, /^[0-9TZ:.-]+ ci-save: /) { sub(/^[0-9TZ:.-]+ /, "", $3); print $3 }' \
    | sort -u) || return 1
  [[ -z $saves ]] || print -r -- $saves >&2
  flaky_count=${#list}
  [[ -z $saves ]] || flaky_count=$(( flaky_count + 1 ))
}
flaky_count=0 flaky_ids="" flaky_from_artifacts=0
# A --tier2 run that passed goes into plain-check.log as check.sh --merge records its own (time,
# lane, tier 2, tree, commit, pass or flaky), so scripts/check.sh --status sees it; the lane shows
# as <lane>(ci). Fails when the log can't be read or the line written.
record_tier2() {
  (( tier2 )) || return 0
  # A failed lookup is a failure (the run is kept), not a run that did not pass.
  local conclusion
  conclusion=$(gh run view $run -R $repo --attempt 1 --json conclusion -q .conclusion 2>/dev/null) && [[ -n $conclusion ]] || return 1
  [[ $conclusion == success ]] || return 0
  local log result=pass file
  log=$(run_log) && [[ -n $log ]] || return 1
  print -r -- $log | awk -F'\t' '$3 ~ /^[0-9TZ:.-]+ flaky-id: / { f = 1 } END { exit !f }' && result=flaky
  (( flaky_from_artifacts )) || [[ -n $flaky_ids ]] && result=flaky
  file=$(git rev-parse --git-common-dir)/plain-check.log
  print -r -- "$(date +%Y-%m-%dT%H:%M) $lane(ci) 2 $source_tree $source_sha $result" >> ${file:A} || return 1
  print -u2 "ci: tier 2 $result recorded for ${source_sha:0:10} (scripts/check.sh --status)"
}
# The lane's compilation caches (a --tier2 run saves them on ci/<lane>): all but the newest of
# each kind are deleted, so lanes never fill the repository's cache space. A failure only warns.
prune_caches() {
  local listed id key seen=()
  listed=$(gh cache list -R $repo --ref refs/heads/$branch --sort created_at --order desc --limit 100 \
    --json id,key -q '.[] | "\(.id) \(.key)"' 2>/dev/null) || { print -u2 "ci: could not list $branch's caches"; return 0; }
  for id key in ${=listed}; do
    if (( ${seen[(Ie)${key%-*}]} )); then
      gh cache delete $id -R $repo >/dev/null 2>&1 || print -u2 "ci: could not delete cache $key"
    else
      seen+=${key%-*}
    fi
  done
}

cleanup_remote() {
  (( pushed )) || return 0
  prune_caches
  # --keep (or a run not found, or not done in 7 h) keeps the branch and the run, never cancelling
  # it; its flaky tests and verdict are still recorded.
  if (( keep )); then
    [[ -n ${run:-} ]] || find_run 6 || true
    if [[ -n $run ]]; then
      note_flaky || print -u2 "ci: could not read run $run's flaky tests"
      record_tier2 || print -u2 "ci: could not record run $run in plain-check.log"
      print -u2 "ci: kept: https://github.com/$repo/actions/runs/$run"
      print -u2 "ci: when done with it: gh run delete $run -R $repo; git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
    else
      print -u2 "ci: no run found for ${commit:0:10}; kept $branch (check: gh run list -R $repo --branch $branch)"
    fi
    return 0
  fi
  (( passed )) || { keep_failed; return 0; }
  # Passed: its flaky tests and verdict recorded, saved first when it had a flaky test, then
  # deleted with its branch. Kept whenever one of those steps fails.
  local flaky=0
  flaky_count=-1
  note_flaky && (( flaky_count >= 0 )) && flaky=$flaky_count || flaky=-1
  if (( flaky < 0 )); then
    print -u2 "ci: kept run $run: its log could not be read (https://github.com/$repo/actions/runs/$run)"
    return 0
  fi
  # A job uploads results only when it failed, had a flaky test or a warm-up retry (ci.yml), so
  # any upload but a matrix row's means there is evidence: it is saved here before the run goes,
  # whatever the log said (gh skips a step's log it can't fetch, which could hide a flaky-id line).
  local uploads
  if ! uploads=$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" --paginate \
      -q '.artifacts[] | select(.name | startswith("matrix-") | not) | .name' 2>/dev/null); then
    print -u2 "ci: kept run $run: its artifacts could not be listed (https://github.com/$repo/actions/runs/$run)"
    return 0
  fi
  if (( flaky )) || [[ -n $uploads ]]; then
    if ! save_run; then
      print -u2 "ci: kept run $run: its logs or artifacts could not be saved (https://github.com/$repo/actions/runs/$run)"
      return 0
    fi
    # The uploaded flaky.txt files (attempt 1's) are the flaky tests too: any the log missed are
    # added to build/flaky.log, and the verdict is FLAKY.
    local -a lists=($ROOT/build/ci-runs/$lane-$run/artifacts/*-a1/**/flaky.txt(N.))
    local extra=""
    if (( $#lists )); then
      extra=$(cat $lists | sort -u | comm -23 - <(print -r -- $flaky_ids | sort -u)) || {
        print -u2 "ci: kept run $run: its flaky.txt files could not be read"; return 0; }
    fi
    if [[ -n $extra ]]; then
      print -r -- $extra | sed "s/^/$(date +%Y-%m-%dT%H:%M) $lane $source_commit /" >> $ROOT/build/flaky.log || {
        print -u2 "ci: kept run $run: build/flaky.log could not be written"; return 0; }
      print -u2 "ci: flaky (from the run's flaky.txt, not in its log), added to build/flaky.log:"
      print -r -- $extra | sed 's/^/  /' >&2
      flaky_from_artifacts=1
    fi
  fi
  if ! record_tier2; then
    print -u2 "ci: kept run $run: it could not be recorded in plain-check.log (https://github.com/$repo/actions/runs/$run)"
    return 0
  fi
  still_passed || return 0
  # Only while the branch is still this run's commit: a newer scripts/ci.sh for the lane keeps its own.
  git push -q --force-with-lease="refs/heads/${branch}:${commit}" origin ":refs/heads/${branch}" 2>/dev/null || true
  local left
  if ! left=$(git ls-remote origin "refs/heads/${branch}" 2>/dev/null); then
    print -u2 "ci: could not check that $branch is gone; check: git ls-remote origin refs/heads/$branch"
  elif [[ ${left%%[[:space:]]*} == $commit ]]; then
    print -u2 "ci: could not delete $branch; delete it with: git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
  fi
  still_passed || return 0
  gh run delete $run -R $repo >/dev/null 2>&1 \
    || print -u2 "ci: could not delete run $run; delete it with: gh run delete $run -R $repo"
}
# The run this script started is its attempt 1 (a new commit). A later attempt is someone's rerun
# from the run's page: this script never cancels or deletes it, and reads its verdict, logs and
# flaky tests from attempt 1 only (--attempt 1). Prints the latest attempt's "<attempt> <status>
# <conclusion>". GitHub has no cancel or delete that checks the attempt, so a rerun started in the
# one call between this check and the cancel or delete is not protected.
run_state() {
  gh run view $run -R $repo --json attempt,status,conclusion -q '"\(.attempt) \(.status) \(.conclusion)"' 2>/dev/null
}
# Read again right before each deletion step, so a rerun (or a lookup that fails) keeps the run.
still_passed() {
  local now
  now=$(run_state) || now=""
  [[ $now == "1 completed success" ]] && return 0
  print -u2 "ci: run $run no longer reads as this script's passed attempt (${now:-lookup failed}); kept: https://github.com/$repo/actions/runs/$run"
  return 1
}
# A run that did not pass is never deleted: a failure's logs are the only record of its cause.
# One still going (ci.sh interrupted) is cancelled, so it does not hold the runners for nothing,
# and kept too. Its flaky tests are recorded and its logs and artifacts saved here when they can
# be; the run and its branch stay either way, and the commands that delete them are printed.
keep_failed() {
  [[ -n ${run:-} ]] || find_run 6 || true
  if [[ -z $run ]]; then
    print -u2 "ci: no run found for ${commit:0:10}; kept $branch (check: gh run list -R $repo --branch $branch)"
    return 0
  fi
  # Only this script's own attempt, still going, is cancelled.
  local now
  now=$(run_state) || now=""
  if [[ $now == 1\ * && $now != "1 completed"* ]]; then
    gh run cancel $run -R $repo >/dev/null 2>&1 || true
    for i in {1..30}; do
      [[ $(run_state || true) == *\ completed\ * ]] && break
      zselect -t 1000 || true
    done
  fi
  note_flaky || print -u2 "ci: could not read run $run's flaky tests"
  # A tier-2 run that passed (ci.sh interrupted after its end) still counts for check.sh --status.
  record_tier2 || print -u2 "ci: could not record run $run in plain-check.log"
  save_run || print -u2 "ci: could not save run $run's logs or artifacts here; they are on its page"
  print -u2 "ci: the run did not pass; kept: https://github.com/$repo/actions/runs/$run"
  print -u2 "ci: when done with it: gh run delete $run -R $repo; git push --force-with-lease=refs/heads/$branch:$commit origin :refs/heads/$branch"
}
# The cleanup is not cut short: a signal during it (an interrupt, the terminal or a pipe closing) is ignored
# until it ends, and it runs without errexit (a warning that can't be written to a closed
# terminal must not end it; every step checks its own result). Before it, INT, TERM and HUP end the script and so start it.
trap 'trap "" INT TERM HUP PIPE; set +e; cleanup_remote; rm -rf $tmp' EXIT
trap 'exit 130' INT TERM
trap 'exit 129' HUP
# A reader of this script's output that goes away (a closed pipe) ends it through the cleanup too.
trap 'exit 141' PIPE

# Set at the very end, once the run passed and its results are here: until then cleanup keeps it.
passed=0
run=""
pushed=1
git push -q -f origin "${commit}:refs/heads/${branch}"
print "ci: pushed $branch (${commit:0:10}); waiting for the run"
# No run found may mean the lookups failed, not that none started: the branch stays, so a run that
# did start is not left without its branch, and a later ci.sh for the lane replaces it.
find_run 60 || { keep=1; print -u2 "ci: no run found for $branch (${commit:0:10}); branch kept: gh run list -R $repo --branch $branch"; exit 1; }
print "ci: run https://github.com/$repo/actions/runs/$run"
# Polled until GitHub says it is completed, one status call every PLAIN_CI_POLL seconds (default
# 600). Every lane shares the account's 5,000 API calls an hour, and `gh run watch --interval 30`
# spent them fast enough to run them out (2026-12-10, 20:55). A failed call (an API error, a 503)
# is only a missed look: the next poll tries again. The verdict is the run's conclusion.
# The pause is zsh's own `zselect` (no child process to leave behind), which an interrupt ends
# at once: an external `sleep` held zsh's trap until it ended. The watch stops 7 h after it began
# (by the clock, each pause cut to what is left): a run still not completed then may only be
# queued, not stuck, so it and its branch are kept, never cancelled, and the script fails.
# (`run_status`: zsh's own `status` is read-only.)
run_status="" deadline=$(( EPOCHSECONDS + 25200 ))
while true; do
  left=$(( deadline - EPOCHSECONDS ))
  (( left > 0 )) || break
  # In hundredths of a second; it returns 1 when the time is up, the normal end.
  zselect -t $(( (poll < left ? poll : left) * 100 )) || true
  run_status=$(gh run view $run -R $repo --attempt 1 --json status -q .status 2>/dev/null) || run_status=""
  [[ $run_status == completed ]] && break
done
if [[ $run_status != completed ]]; then
  keep=1
  print -u2 "ci: run $run not completed after 7 h; kept with its branch $branch: https://github.com/$repo/actions/runs/$run"
  exit 1
fi
conclusion=""
if [[ $run_status == completed ]]; then
  for i in {1..5}; do
    conclusion=$(gh run view $run -R $repo --attempt 1 --json conclusion -q .conclusion 2>/dev/null) && [[ -n $conclusion ]] && break
    sleep 10
  done
fi
rc=0 run_ok=0
if [[ $conclusion == success ]]; then run_ok=1; else rc=1; fi
gh run view $run -R $repo --attempt 1 --json jobs -q '.jobs[] | "\(.conclusion // .status)\t\(.name)\t\((((.completedAt | fromdateiso8601) - (.startedAt | fromdateiso8601)) / 60 | floor)) min"' 2>/dev/null \
  | column -t -s $'\t' || true
# Each test job's scripts/test.sh summary lines (PASS, FLAKY, FAIL and their test ids), and the
# Smoke jobs' failed tests.
{ run_log 2>/dev/null || true; } \
  | grep -E $'^[^\t]*\t[^\t]*\t[0-9TZ:.-]+ ((PASS|FLAKY|FAIL) |  [A-Za-z]+Tests/|[0-9]+s Failed )' \
  | sed -E $'s/\t[^\t]*\t[0-9TZ:.-]+ /: /' | awk '!seen[$0]++' | head -80 || true
# What did not pass there (failed twice, timed out, or never ran): the hosted runners are slow
# (3 cores), so confirm these on a test Mac before treating them as failures.
reruns=$({ run_log 2>/dev/null || true; } \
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
    # Attempt 1's rows only (ci.yml names each artifact with its attempt).
    for d in $tmp/dl/matrix-*-a1(N/); do
      cp -R $d/. $out/
      [[ -f $d/summary.txt ]] && cat $d/summary.txt >> $tmp/summary.txt
    done
    [[ -f $tmp/summary.txt ]] && mv $tmp/summary.txt $out/summary.txt
    # Every row the run had must be here with its shots (a download skips an expired artifact
    # without failing): a row missing keeps the run.
    rows_missing=()
    if row_list=$(gh run view $run -R $repo --attempt 1 --json jobs \
        -q '.jobs[] | select(.name | startswith("matrix ")) | .name | sub("^matrix "; "")' 2>/dev/null); then
      for row in ${(f)row_list}; do
        shots=($tmp/dl/matrix-$row-a1/**/*.png(N.))
        (( $#shots )) || rows_missing+=$row
      done
      [[ -n $row_list ]] || rows_missing+="(no matrix jobs listed)"
    else
      rows_missing+="(the job list could not be read)"
    fi
    if (( $#rows_missing )); then
      print -u2 "ci: matrix rows missing here: $rows_missing; the run is kept"
      run_ok=0; (( rc )) || rc=1
    fi
    # The results are here only with their contact sheets: without them the run is kept.
    sheets=()
    scripts/matrix.sh --sheets-only --out $out && sheets=($out/sheets/*.png(N)) || true
    if (( ${#sheets} == 0 )); then
      print -u2 "ci: could not make the contact sheets here; the run is kept"
      run_ok=0; (( rc )) || rc=1
    fi
    print "ci: matrix results in $out"
  else
    print -u2 "ci: could not download the matrix rows; the run is kept"
    run_ok=0; (( rc )) || rc=1
  fi
fi
passed=$run_ok
exit $rc
