#!/bin/zsh
# The simulator perf A/B: is <candidate> slower than <base>? The perf gate until the device is
# offered (docs/research/sim-accuracy.md). perf-gate.sh is unchanged and still the device gate.
#
# Usage: scripts/perf-ab.sh <base-ref> [<candidate-ref>] [--host m6desk|macdesk|auto]
#                           [--tests testLaunch,testBarSwipe,...] [--rounds N] [--max-rounds N] [--no-log]
#   <candidate-ref> defaults to HEAD (committed work only; uncommitted changes are not measured).
#   --host     the test Mac for the whole A/B (default auto: the one with the most free job slots
#              and the lowest load, picked once at the start; both builds always run on that one).
#   --tests    the PerfTests to run (default: every budgeted test the simulator measures; the
#              hitch tests are device only).
#   --rounds   rounds of both builds (default simAb.rounds in perf/budgets.json); inconclusive
#              metrics get more rounds, their tests only, up to --max-rounds (simAb.maxRounds).
#   --no-log   leave docs/perf-log.md alone.
#
# What it does: ships both refs' trees (git archive) to <host>:~/plain-lanes/<lane>-ab, builds each
# for testing in Release there in its own derived data, then on one fresh plain-*-ab-duo simulator
# (iPhone Duo) runs the tests in rounds: base then candidate, the order flipped every round. It
# takes a job slot through the shared queue (/tmp/plain-sim-{1,2}.lock, like plain-remote and
# scripts/lib/remote.zsh), builds there, then also takes the host's other slot before measuring,
# so no other job shares the host while it measures (waited for at most simAb.quietWaitSeconds),
# and before each run waits for the host's load to drop (simAb.maxLoadPerCore, at most
# simAb.loadWaitSeconds). Past either wait it refuses (exit 3) instead of measuring a busy host.
# One A/B per host at a time (/tmp/plain-perf-ab.lock).
#
# The decision per metric is scripts/lib/perf_ab.py's: the median difference, a paired-round
# bootstrap interval, and a margin of max(slack, simAb.minEffect x base median).
# Output: the table, results in build/perf-ab/<stamp>/, and two `sim-ab` rows in docs/perf-log.md.
# Exit codes: 0 no metric worse, 1 a metric worse (or the candidate failed tests the base passed),
# 2 build or setup failure, 3 host busy (refused), 4 a metric still inconclusive after max rounds.
set -euo pipefail
SELF=${0:A}

# ---------------------------------------------------------------- on the test Mac
# Layout of $AB_DIR: base/ and cand/ (the trees), tool/ (this script, perf_ab.py, sim.zsh,
# budgets.json), out/ (logs, samples, the report), dd-base/ dd-cand/ spm/ (build output).
if [[ ${1:-} == --on-host || ${1:-} == --measure ]]; then
  D=$AB_DIR
  T=$D/tool
  B=$T/budgets.json
  mkdir -p $D/out
  cd $D
  ab() { jq -r ".simAb.$1" $B; }

  if [[ $1 == --on-host ]]; then
    # One A/B per host: a second one would take a slot and wait on the other forever.
    if [[ -z ${AB_LOCKED:-} ]]; then
      AB_LOCKED=1 exec /usr/bin/lockf -s -t 0 /tmp/plain-perf-ab.lock zsh $SELF --on-host
    fi
    echo "== $(hostname -s), slot $AB_SLOT: building base and candidate (Release, arm64)"
    for arm in base cand; do
      if ! (cd $D/$arm && xcodegen generate --quiet && xcodebuild build-for-testing -project Plain.xcodeproj \
        -scheme Plain -testPlan Perf -configuration Release -destination 'generic/platform=iOS Simulator' \
        ARCHS=arm64 -derivedDataPath $D/dd-$arm -clonedSourcePackagesDirPath $D/spm >$D/out/build-$arm.log 2>&1); then
        grep -E 'error:' $D/out/build-$arm.log | sort -u | head -20 || true
        print -u2 "perf-ab: the $arm build failed (out/build-$arm.log)"
        exit 2
      fi
    done
    # Measure only with the host to ourselves: hold its other slot too.
    other=$(( 3 - AB_SLOT ))
    echo "== waiting for slot $other (at most $(ab quietWaitSeconds) s) so nothing else runs while measuring"
    r=0
    /usr/bin/lockf -s -k -t $(ab quietWaitSeconds) /tmp/plain-sim-$other.lock zsh $SELF --measure || r=$?
    if (( r == 75 )); then
      print -u2 "perf-ab: the host's other slot stayed busy for $(ab quietWaitSeconds) s; refusing to measure a shared host"
      exit 3
    fi
    exit $r
  fi

  # --measure: both slots held.
  source $T/sim.zsh
  prefix=${AB_SIM_PREFIX:-plain}
  [[ $prefix == plain* ]] || { print -u2 "AB_SIM_PREFIX must start with plain"; exit 2; }
  sim=$prefix-ab-duo
  old=$(sim_udid $sim); [[ -n $old ]] && { xcrun simctl shutdown $old 2>/dev/null || true; xcrun simctl delete $old || true; }
  udid=$(sim_new $sim com.apple.CoreSimulator.SimDeviceType.iPhone-Duo com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4)
  trap 'xcrun simctl shutdown $udid 2>/dev/null || true; xcrun simctl delete $udid 2>/dev/null || true' EXIT
  sim_boot $udid
  runtime=$(xcrun simctl list devices -j | jq -r --arg u $udid '[.devices | to_entries[] | select(any(.value[]; .udid == $u)) | .key][0]')
  xcrun simctl list runtimes -j | jq -r --arg id $runtime '.runtimes[] | select(.identifier == $id) | "iOS \(.version) (\(.buildversion))"' >$D/out/os.txt

  ncpu=$(sysctl -n hw.ncpu)
  max_load=$(jq -r --argjson n $ncpu '.simAb.maxLoadPerCore * $n' $B)
  load_wait=$(ab loadWaitSeconds)
  quiet() {  # waits for the 1-minute load to drop under max_load; refuses past load_wait
    local i load
    for (( i = 0; i <= load_wait / 15; i++ )); do
      load=$(sysctl -n vm.loadavg | awk '{ print $2 }')
      if (( load < max_load )); then print -r -- $load >>$D/out/loads.txt; return 0; fi
      (( i == 0 )) && echo "   load $load, waiting for under $max_load"
      sleep 15
    done
    print -u2 "perf-ab: load stayed over $max_load for $load_wait s; refusing (other work on the host)"
    exit 3
  }

  typeset -A test_of filter_of scale_of
  for m in ${(f)AB_METRICS}; do
    test_of[$m]=$(jq -r --arg m $m '.metrics[$m].test' $B)
    filter_of[$m]=$(jq -r --arg m $m '.metrics[$m].filter' $B)
    scale_of[$m]=$(jq -r --arg m $m '.metrics[$m].scale' $B)
  done
  touch $D/out/samples.jsonl $D/out/failures.txt
  run() {  # $1 arm, $2 round (0 = warm-up, not counted), then test names
    local arm=$1 round=$2 t m json only=() bundle log rc=0
    shift 2
    local -a ran=("$@")
    quiet
    for t in "$@"; do only+=(-only-testing:PlainUITests/PerfTests/$t); done
    bundle=$D/out/$arm-$round.xcresult
    log=$D/out/$arm-$round.log
    rm -rf $bundle
    xcodebuild test-without-building -xctestrun $D/dd-$arm/Build/Products/*.xctestrun(N[1]) -destination id=$udid \
      -resultBundlePath $bundle $only -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
      -maximum-test-execution-time-allowance 600 >$log 2>&1 || rc=$?
    (( round == 0 )) && { rm -rf $bundle; return 0; }
    (( rc )) && print -r -- "$arm round $round: tests failed ($log)" >>$D/out/failures.txt
    json=$(xcrun xcresulttool get test-results metrics --path $bundle 2>/dev/null || print -r -- '[]')
    for m in ${(k)test_of}; do
      (( ${ran[(Ie)${${test_of[$m]#PerfTests/}%\(\)}]} )) || continue
      jq -c --arg t ${test_of[$m]} --argjson k ${scale_of[$m]} --arg arm $arm --argjson r $round --arg m $m \
        "{arm: \$arm, round: \$r, metric: \$m, values: ([.[] | select(.testIdentifier | startswith(\$t)) | .testRuns[].metrics[] | select(${filter_of[$m]})][0].measurements // [] | map(. * \$k))}" \
        <<<"$json" >>$D/out/samples.jsonl 2>/dev/null || true
    done
    rm -rf $bundle
    echo "   $arm round $round done (load $(tail -1 $D/out/loads.txt), exit $rc)"
  }

  tests=(${=AB_TESTS})
  analyze() { /usr/bin/python3 -I $T/perf_ab.py $D/out/samples.jsonl $B $D/out/summary.json ${(f)AB_METRICS} >$D/out/table.md; }
  echo "== measuring on $udid ($(cat $D/out/os.txt)): ${#tests} tests, $AB_ROUNDS rounds, up to $AB_MAX_ROUNDS"
  # Warm-up: the first launch after a boot or an install is slow on both builds alike; spend it.
  run base 0 testLaunch; run cand 0 testLaunch
  round=0
  todo=($tests)
  while (( ${#todo} )); do
    round=$(( round + 1 ))
    echo "== round $round: ${(j:, :)todo}"
    if (( round % 2 )); then run base $round $todo; run cand $round $todo
    else run cand $round $todo; run base $round $todo; fi
    (( round < AB_ROUNDS )) && continue
    analyze
    (( round >= AB_MAX_ROUNDS )) && break
    todo=()
    for m in ${(f)AB_METRICS}; do
      [[ $(jq -r --arg m $m '.[$m].verdict' $D/out/summary.json) == inconclusive ]] || continue
      t=${${test_of[$m]#PerfTests/}%\(\)}
      (( ${todo[(Ie)$t]} )) || todo+=$t
    done
  done
  print -r -- $round >$D/out/rounds.txt
  exit 0
fi

# ---------------------------------------------------------------- the driver (any checkout)
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/remote.zsh"
BUDGETS=perf/budgets.json
LOG=docs/perf-log.md

base_ref="" cand_ref="" host=auto tests_arg="" rounds="" max_rounds="" log=1
while (( $# )); do
  case $1 in
    --host) host=$2; shift ;;
    --tests) tests_arg=$2; shift ;;
    --rounds) rounds=$2; shift ;;
    --max-rounds) max_rounds=$2; shift ;;
    --no-log) log=0 ;;
    -*) print -u2 "unknown option $1"; exit 2 ;;
    *) if [[ -z $base_ref ]]; then base_ref=$1; elif [[ -z $cand_ref ]]; then cand_ref=$1; else print -u2 "too many refs"; exit 2; fi ;;
  esac
  shift
done
[[ -n $base_ref ]] || { sed -n '2,12p' $SELF | sed 's/^# \{0,1\}//'; exit 2; }
[[ -n $cand_ref ]] || {
  cand_ref=HEAD
  git diff --quiet HEAD -- . ':!docs/perf-log.md' || echo "note: uncommitted changes are not measured (the candidate is HEAD)"
}
base_sha=$(git rev-parse --verify "$base_ref^{commit}") || exit 2
cand_sha=$(git rev-parse --verify "$cand_ref^{commit}") || exit 2
rounds=${rounds:-$(jq -r .simAb.rounds $BUDGETS)}
max_rounds=${max_rounds:-$(jq -r .simAb.maxRounds $BUDGETS)}
(( max_rounds >= rounds )) || max_rounds=$rounds

# The metrics and tests: every budgeted metric the simulator measures, or those of --tests.
metrics=() tests=()
for m in ${(f)"$(jq -r '.metrics | to_entries[] | select(.value.deviceOnly != true) | .key' $BUDGETS)"}; do
  t=$(jq -r --arg m $m '.metrics[$m].test' $BUDGETS); t=${${t#PerfTests/}%\(\)}
  if [[ -n $tests_arg ]] && (( ! ${${(s:,:)tests_arg}[(Ie)$t]} )); then continue; fi
  metrics+=$m
  (( ${tests[(Ie)$t]} )) || tests+=$t
done
(( ${#tests} )) || { print -u2 "no budgeted simulator test matches --tests $tests_arg"; exit 2; }

ssh_opts=(-o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
if [[ $host == auto ]]; then
  # Pick once: the most free slots, then the lowest load per core. The whole A/B stays there.
  best="" best_score=""
  for h in m6desk macdesk; do
    info=$(ssh $ssh_opts $h 'n=0; for s in 1 2; do /usr/bin/lockf -s -t 0 /tmp/plain-sim-$s.lock true && n=$((n+1)); done; echo $n $(/usr/sbin/sysctl -n hw.ncpu) $(/usr/sbin/sysctl -n vm.loadavg | /usr/bin/awk "{print \$2}")' 2>/dev/null) || continue
    score=$(awk -v i="$info" 'BEGIN { split(i, a, " "); printf "%.3f", a[1] * 100 - a[3] / a[2] }')
    if [[ -z $best ]] || (( score > best_score )); then best=$h best_score=$score; fi
  done
  [[ -n $best ]] || { print -u2 "no test Mac reachable"; exit 2; }
  host=$best
fi
[[ $host == (m6desk|macdesk) ]] || { print -u2 "--host must be m6desk, macdesk or auto (never this Mac or the device)"; exit 2; }
lane=$(remote_lane)-ab
dir=plain-lanes/$lane
stamp=$(date +%Y%m%d-%H%M%S)
out=build/perf-ab/$stamp
mkdir -p $out
sim_prefix=${PLAIN_SIM_PREFIX:-plain-$(remote_lane)}
[[ $sim_prefix == plain* ]] || { print -u2 "PLAIN_SIM_PREFIX must start with plain"; exit 2; }

cleanup_cmd="u=\$(xcrun simctl list devices -j | jq -r --arg n $sim_prefix-ab-duo '[.devices[][] | select(.name == \$n)][0].udid // empty'); if [[ -n \$u ]]; then xcrun simctl shutdown \$u 2>/dev/null; xcrun simctl delete \$u; fi; rm -rf ~/$dir"
cleanup() { ssh $ssh_opts $host "zsh -lc ${(q)cleanup_cmd}" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

echo "== perf A/B on $host: base $base_ref (${base_sha[1,8]}) vs candidate $cand_ref (${cand_sha[1,8]}); tests: ${(j:, :)tests}"
ssh $ssh_opts $host "rm -rf ~/$dir && mkdir -p ~/$dir/base ~/$dir/cand ~/$dir/tool"
git archive $base_sha | ssh $ssh_opts $host "tar -x -C ~/$dir/base"
git archive $cand_sha | ssh $ssh_opts $host "tar -x -C ~/$dir/cand"
scp -q $SELF scripts/lib/perf_ab.py scripts/lib/sim.zsh $BUDGETS $host:$dir/tool/

{
  print -r -- "export AB_DIR=\$HOME/$dir AB_ROUNDS=$rounds AB_MAX_ROUNDS=$max_rounds AB_SIM_PREFIX=$sim_prefix"
  print -r -- "export AB_TESTS=${(q)${(j: :)tests}} AB_METRICS=${(q)${(F)metrics}}"
} >$out/env.zsh
scp -q $out/env.zsh $host:$dir/tool/env.zsh
held='for f in /tmp/plain-priority.*; do [ -e "$f" ] || continue; [ "$f" = /tmp/plain-priority.'$(remote_lane)' ] && continue; [ -n "$(find "$f" -mmin -180 2>/dev/null)" ] && exit 1; done; exit 0'
wait_limit=${PLAIN_AB_WAIT:-3600}
start=$SECONDS r=75
while (( SECONDS - start < wait_limit )); do
  r=0
  ssh $ssh_opts $host "/bin/sh -c ${(q)held} || exit 75
    for s in 1 2; do /usr/bin/lockf -s -t 0 -k /tmp/plain-sim-\$s.lock zsh -lc \". \$HOME/$dir/tool/env.zsh; AB_SLOT=\$s zsh \$HOME/$dir/tool/perf-ab.sh --on-host\"; r=\$?; [ \$r -ne 75 ] && exit \$r; done; exit 75" || r=$?
  (( r != 75 )) && break
  sleep 20
done
(( r == 75 )) && { print -u2 "perf-ab: no free slot on $host in $wait_limit s; refusing"; exit 3; }
rsync -az --exclude '*.xcresult' "$host:$dir/out/" $out/ 2>/dev/null || true
(( r == 0 )) || { print -u2 "perf-ab: stopped with exit $r (logs: $out)"; exit $r; }

# ---------------------------------------------------------------- report and log
os_build=$(cat $out/os.txt 2>/dev/null || echo "iOS unknown")
done_rounds=$(cat $out/rounds.txt)
loads=$(sort -n $out/loads.txt | sed -n '1p;$p' | paste -sd- -)
{
  echo "Perf A/B on $host ($os_build), base ${base_sha[1,8]} vs candidate ${cand_sha[1,8]}: $rounds rounds of every test, $done_rounds in all; load ${loads:-?}"
  echo
  cat $out/table.md
  [[ -s $out/failures.txt ]] && { echo; echo "Test failures:"; sed 's/^/- /' $out/failures.txt; }
} | tee $out/report.md

summary=$out/summary.json
worse=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "worse") | .key' $summary)"})
better=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "better") | .key' $summary)"})
unsure=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "inconclusive" or .value.verdict == "no data") | .key' $summary)"})
base_fail=$(grep -c '^base ' $out/failures.txt || true)
cand_fail=$(grep -c '^cand ' $out/failures.txt || true)
code=0 verdict=pass
(( ${#unsure} )) && { code=4; verdict=inconclusive; }
(( ${#worse} || cand_fail > base_fail )) && { code=1; verdict=FAIL; }

if (( log )); then
  cells() {  # $1 base|cand: the row's metric cells, in the log's column order
    local m c line=""
    for m in ${(f)"$(jq -r '.metrics | keys_unsorted[]' $BUDGETS)"}; do
      if [[ $(jq -r --arg m $m '.metrics[$m].deviceOnly // false' $BUDGETS) == true ]]; then c="n/a"
      else c=$(jq -r --arg m $m --arg a $1 '.[$m][$a] // empty | . * 10 | round / 10' $summary); fi
      line+=" ${c:-—} |"
    done
    print -r -- $line
  }
  when=$(date +%Y-%m-%d\ %H:%M)
  note="$done_rounds rounds on one test Mac, load ${loads:-?}"
  echo "| $when | ${base_sha[1,8]} | sim-ab |$(cells base) $os_build | A/B base for ${cand_sha[1,8]} (scripts/perf-ab.sh, $note) |" >>$LOG
  detail=""
  (( ${#worse} )) && detail+="; worse: ${(j:, :)worse}"
  (( ${#better} )) && detail+="; better: ${(j:, :)better}"
  (( ${#unsure} )) && detail+="; inconclusive: ${(j:, :)unsure}"
  (( cand_fail > base_fail )) && detail+="; candidate test failures: $cand_fail (base $base_fail)"
  echo "| $when | ${cand_sha[1,8]} | sim-ab |$(cells cand) $os_build | $verdict (A/B against the row above, $note$detail) |" >>$LOG
  echo "logged to $LOG"
fi
echo "results: $out"
exit $code
