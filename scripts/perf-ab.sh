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
# What it does: ships both refs' trees (git archive) to <host>:~/plain-lanes/<lane>-ab-<stamp>,
# builds each for testing in Release there in its own derived data, then on one fresh
# plain-<lane>-ab-<stamp> simulator (iPhone Duo) runs the tests in rounds: base then candidate,
# the order flipped every round. It takes a job slot through the shared queue
# (/tmp/plain-sim-{1,2}.lock and the priority marks, like plain-remote and scripts/lib/remote.zsh),
# builds there, then also takes the host's other slot before measuring, so no other queued job
# shares the host while it measures (waited for at most simAb.quietWaitSeconds), and before each
# run waits for the host's load to drop (simAb.maxLoadPerCore, at most simAb.loadWaitSeconds).
# Past either wait it refuses (exit 3) instead of measuring a busy host. One A/B per host at a
# time (/tmp/plain-perf-ab.lock). Every step has a time limit, and the whole job
# simAb.deadlineSeconds; the driver stops the remote job and removes its folder and simulator when
# it ends, however it ends.
#
# The decision per metric is scripts/lib/perf_ab.py's: per round, the candidate's median minus
# the base's; a Student t interval over the rounds; a margin of max(slack, simAb.minEffect x base).
# Output: the table, results in build/perf-ab/<stamp>/, and two `sim-ab` rows in docs/perf-log.md.
# Exit codes: 0 no metric worse, 1 a metric worse or a test the candidate failed and the base
# passed, 2 build or setup failure, 3 host busy (refused) or past the deadline, 4 a metric still
# inconclusive after the last round, or a test the base failed (no valid baseline).
set -euo pipefail
SELF=${0:A}

# Runs a command with a time limit in seconds; the kill reaches the command itself.
tmo() {
  local secs=$1; shift
  if [[ -x /usr/bin/timeout ]]; then /usr/bin/timeout -k 30 $secs "$@"
  else perl -e 'alarm shift; exec @ARGV or die "exec: $!"' $secs "$@"; fi
}

# ---------------------------------------------------------------- on the test Mac
# Layout of $AB_DIR: base/ and cand/ (the trees), tool/ (this script, perf_ab.py, sim.zsh,
# budgets.json, env.zsh), out/ (logs, samples, the report), dd-base/ dd-cand/ spm/ (build output).
if [[ ${1:-} == --on-host || ${1:-} == --measure ]]; then
  D=$AB_DIR
  T=$D/tool
  B=$T/budgets.json
  mkdir -p $D/out
  cd $D
  ab() { jq -r ".simAb.$1" $B; }

  if [[ $1 == --on-host ]]; then
    # One A/B per host: two would each hold one slot and wait on the other's.
    if [[ -z ${AB_LOCKED:-} ]]; then
      AB_LOCKED=1 exec /usr/bin/lockf -s -k -t 0 /tmp/plain-perf-ab.lock zsh $SELF --on-host
    fi
    echo "== $(hostname -s), slot $AB_SLOT: building base and candidate (Release, arm64)"
    for arm in base cand; do
      if ! (cd $D/$arm && tmo 300 xcodegen generate --quiet && tmo 1800 xcodebuild build-for-testing -project Plain.xcodeproj \
        -scheme Plain -testPlan Perf -configuration Release -destination 'generic/platform=iOS Simulator' \
        ARCHS=arm64 -derivedDataPath $D/dd-$arm -clonedSourcePackagesDirPath $D/spm >$D/out/build-$arm.log 2>&1); then
        grep -E 'error:' $D/out/build-$arm.log | sort -u | head -20 || true
        print -u2 "perf-ab: the $arm build failed or timed out (out/build-$arm.log)"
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
  udid=$(sim_new $AB_SIM com.apple.CoreSimulator.SimDeviceType.iPhone-Duo com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4)
  print -r -- $udid >$D/out/udid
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
  # A failed test is logged as "<arm> <round> <test>". A test that recorded no value counts as failed.
  run() {  # $1 arm, $2 round (0 = warm-up, not counted), then test names
    local arm=$1 round=$2 t m json line only=() bundle log rc=0
    shift 2
    local -a ran=("$@") failed=()
    quiet
    for t in $ran; do only+=(-only-testing:PlainUITests/PerfTests/$t); done
    bundle=$D/out/$arm-$round.xcresult
    log=$D/out/$arm-$round.log
    rm -rf $bundle
    tmo $(( 300 * ${#ran} + 300 )) xcodebuild test-without-building -xctestrun $D/dd-$arm/Build/Products/*.xctestrun(N[1]) \
      -destination id=$udid -resultBundlePath $bundle $only -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 600 >$log 2>&1 || rc=$?
    (( round == 0 )) && { rm -rf $bundle; return 0; }
    json=$(tmo 180 xcrun xcresulttool get test-results metrics --path $bundle 2>/dev/null || print -r -- '[]')
    # A test passed only when xcodebuild says so: a crash, a timeout or a runner failure leaves
    # no "passed" line even when some of its values were recorded.
    for t in $ran; do
      grep -q "^Test Case '-\[PlainUITests.PerfTests $t\]' passed" $log 2>/dev/null || failed+=$t
    done
    for m in ${(k)test_of}; do
      t=${${test_of[$m]#PerfTests/}%\(\)}
      (( ${ran[(Ie)$t]} )) || continue
      line=$(jq -c --arg t ${test_of[$m]} --argjson k ${scale_of[$m]} --arg arm $arm --argjson r $round --arg m $m \
        "{arm: \$arm, round: \$r, metric: \$m, values: ([.[] | select(.testIdentifier | startswith(\$t)) | .testRuns[].metrics[] | select(${filter_of[$m]})][0].measurements // [] | map(. * \$k))}" \
        <<<"$json" 2>/dev/null) || line=""
      if [[ -z $line || $(jq '.values | length' <<<"$line") == 0 ]]; then
        (( ${failed[(Ie)$t]} )) || failed+=$t
      else
        print -r -- $line >>$D/out/samples.jsonl
      fi
    done
    for t in $failed; do print -r -- "$arm $round $t" >>$D/out/failures.txt; done
    rm -rf $bundle
    echo "   $arm round $round done (load $(tail -1 $D/out/loads.txt), exit $rc${failed:+, failed: ${(j:, :)failed}})"
  }

  tests=(${=AB_TESTS})
  analyze() { /usr/bin/python3 -I $T/perf_ab.py $D/out/samples.jsonl $B $D/out/summary.json $AB_ROUNDS ${(f)AB_METRICS} >$D/out/table.md; }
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
    # A failed test gets no more rounds: the gate already fails or refuses on it.
    todo=()
    for m in ${(f)AB_METRICS}; do
      [[ $(jq -r --arg m $m '.[$m].verdict' $D/out/summary.json) == inconclusive ]] || continue
      t=${${test_of[$m]#PerfTests/}%\(\)}
      grep -q " $t\$" $D/out/failures.txt && continue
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
[[ -n $base_ref ]] || { sed -n '2,13p' $SELF | sed 's/^# \{0,1\}//'; exit 2; }
if [[ -z $cand_ref ]]; then
  cand_ref=HEAD
  git diff --quiet HEAD -- . ':!docs/perf-log.md' || echo "note: uncommitted changes are not measured (the candidate is HEAD)"
fi
base_sha=$(git rev-parse --verify "$base_ref^{commit}") || exit 2
cand_sha=$(git rev-parse --verify "$cand_ref^{commit}") || exit 2
rounds=${rounds:-$(jq -r .simAb.rounds $BUDGETS)}
max_rounds=${max_rounds:-$(jq -r .simAb.maxRounds $BUDGETS)}
[[ $rounds == <-> && $max_rounds == <-> ]] && (( rounds >= 2 )) || { print -u2 "--rounds must be 2 or more"; exit 2; }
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
    info=$(ssh $ssh_opts $h 'n=0; for s in 1 2; do /usr/bin/lockf -s -k -t 0 /tmp/plain-sim-$s.lock true && n=$((n+1)); done; echo $n $(/usr/sbin/sysctl -n hw.ncpu) $(/usr/sbin/sysctl -n vm.loadavg | /usr/bin/awk "{print \$2}")' 2>/dev/null) || continue
    score=$(awk -v i="$info" 'BEGIN { split(i, a, " "); printf "%.3f", a[1] * 100 - a[3] / a[2] }')
    if [[ -z $best ]] || (( score > best_score )); then best=$h best_score=$score; fi
  done
  [[ -n $best ]] || { print -u2 "no test Mac reachable"; exit 2; }
  host=$best
fi
[[ $host == (m6desk|macdesk) ]] || { print -u2 "--host must be m6desk, macdesk or auto (never this Mac or the device)"; exit 2; }
lane=$(remote_lane)
stamp=$(date +%Y%m%d-%H%M%S)-$$
# Unique per invocation: two A/Bs from one lane never share a folder or a simulator.
dir=plain-lanes/$lane-ab-$stamp
sim_name=plain-$lane-ab-$stamp
[[ $sim_name =~ '^[A-Za-z0-9._-]+$' ]] || { print -u2 "the lane name must be letters, digits, . _ -"; exit 2; }
out=build/perf-ab/$stamp
mkdir -p $out

# Stops the remote job (its processes all carry the folder's path; the [p] keeps the pattern from
# matching this command's own shell), deletes its simulator, then its folder. Safe to run twice.
# The command names the folder only in two pieces, so the pattern never matches its own shell.
pat="[p]${dir#p}/"
cleanup_cmd="b=~/plain-lanes; n=${dir#plain-lanes/}; pkill -f ${(q)pat}tool/perf-ab.sh; sleep 2; pkill -9 -f ${(q)pat} 2>/dev/null; u=\$(cat \$b/\$n/out/udid 2>/dev/null); [[ -z \$u ]] && u=\$(xcrun simctl list devices -j | jq -r --arg n $sim_name '[.devices[][] | select(.name == \$n)][0].udid // empty'); if [[ -n \$u ]]; then xcrun simctl shutdown \$u 2>/dev/null; xcrun simctl delete \$u; fi; rm -rf \$b/\$n; true"
cleanup() { tmo 300 ssh $ssh_opts $host "zsh -lc ${(q)cleanup_cmd}" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

echo "== perf A/B on $host: base $base_ref (${base_sha[1,8]}) vs candidate $cand_ref (${cand_sha[1,8]}); tests: ${(j:, :)tests}"
tmo 60 ssh $ssh_opts $host "mkdir -p ~/$dir/base ~/$dir/cand ~/$dir/tool"
git archive $base_sha | tmo 600 ssh $ssh_opts $host "tar -x -C ~/$dir/base"
git archive $cand_sha | tmo 600 ssh $ssh_opts $host "tar -x -C ~/$dir/cand"
{
  print -r -- "export AB_DIR=\$HOME/$dir AB_SIM=$sim_name AB_ROUNDS=$rounds AB_MAX_ROUNDS=$max_rounds"
  print -r -- "export AB_TESTS=${(q)${(j: :)tests}} AB_METRICS=${(q)${(F)metrics}}"
} >$out/env.zsh
tmo 120 scp -q -o ConnectTimeout=10 scripts/lib/perf_ab.py scripts/lib/sim.zsh $BUDGETS $out/env.zsh $host:$dir/tool/
tmo 120 scp -q -o ConnectTimeout=10 $SELF $host:$dir/tool/perf-ab.sh

held='for f in /tmp/plain-priority.*; do [ -e "$f" ] || continue; [ "$f" = /tmp/plain-priority.'$lane' ] && continue; [ -n "$(find "$f" -mmin -180 2>/dev/null)" ] && exit 1; done; exit 0'
wait_limit=${PLAIN_AB_WAIT:-3600}
deadline=$(jq -r .simAb.deadlineSeconds $BUDGETS)
start=$SECONDS r=75
while (( SECONDS - start < wait_limit )); do
  r=0
  # The job's own time limit (the deadline) starts when it gets a slot.
  tmo $(( deadline + 120 )) ssh $ssh_opts $host "/bin/sh -c ${(q)held} || exit 75
    for s in 1 2; do /usr/bin/lockf -s -t 0 -k /tmp/plain-sim-\$s.lock perl -e 'alarm shift; exec @ARGV' $deadline zsh -lc \". \$HOME/$dir/tool/env.zsh; AB_SLOT=\$s zsh \$HOME/$dir/tool/perf-ab.sh --on-host\"; r=\$?; [ \$r -ne 75 ] && exit \$r; done; exit 75" || r=$?
  (( r != 75 )) && break
  sleep 20
done
(( r == 75 )) && { print -u2 "perf-ab: no free slot on $host in $wait_limit s; refusing"; exit 3; }
(( r == 124 || r == 137 || r == 142 )) && { print -u2 "perf-ab: past the ${deadline} s deadline; stopped"; r=3; }
tmo 600 rsync -az -e "ssh ${ssh_opts[*]}" --exclude '*.xcresult' "$host:$dir/out/" $out/ 2>/dev/null || true
(( r == 0 )) || { print -u2 "perf-ab: stopped with exit $r (logs: $out)"; exit $r; }

# ---------------------------------------------------------------- report and log
os_build=$(cat $out/os.txt 2>/dev/null || echo "iOS unknown")
done_rounds=$(cat $out/rounds.txt)
loads=$(sort -n $out/loads.txt | sed -n '1p;$p' | paste -sd- -)
summary=$out/summary.json
worse=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "worse") | .key' $summary)"}); worse=(${worse:#})
better=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "better") | .key' $summary)"}); better=(${better:#})
unsure=(${(f)"$(jq -r 'to_entries[] | select(.value.verdict == "inconclusive" or .value.verdict == "no data") | .key' $summary)"}); unsure=(${unsure:#})
# Tests by build: a test the candidate failed and the base never did is the candidate's; a test
# the base failed leaves no valid baseline for it.
base_failed=(${(f)"$(awk '$1 == "base" { print $3 }' $out/failures.txt | sort -u)"}); base_failed=(${base_failed:#})
cand_failed=(${(f)"$(awk '$1 == "cand" { print $3 }' $out/failures.txt | sort -u)"}); cand_failed=(${cand_failed:#})
cand_only=(${cand_failed:|base_failed})
code=0 verdict=pass
(( ${#unsure} || ${#base_failed} )) && { code=4; verdict=inconclusive; }
(( ${#worse} || ${#cand_only} )) && { code=1; verdict=FAIL; }
{
  echo "Perf A/B on $host ($os_build), base ${base_sha[1,8]} vs candidate ${cand_sha[1,8]}: $rounds rounds of every test, $done_rounds in all; load ${loads:-?}"
  echo
  cat $out/table.md
  if [[ -s $out/failures.txt ]]; then
    echo
    echo "Failed tests (build, round, test):"
    sed 's/^/- /' $out/failures.txt
  fi
  echo
  echo "Verdict: $verdict"
} | tee $out/report.md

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
  (( ${#cand_only} )) && detail+="; candidate failed: ${(j:, :)cand_only}"
  (( ${#base_failed} )) && detail+="; base failed: ${(j:, :)base_failed}"
  echo "| $when | ${cand_sha[1,8]} | sim-ab |$(cells cand) $os_build | $verdict (A/B against the row above, $note$detail) |" >>$LOG
  echo "logged to $LOG"
fi
echo "results: $out"
exit $code
