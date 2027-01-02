#!/bin/zsh
# The simulator perf A/B: is <candidate> slower than <base>? Run against the tag perf-baseline,
# alongside a release, never holding it (docs/testing.md).
# perf-gate.sh is the device gate, once at the end of a body of work.
#
# Usage: scripts/perf-ab.sh <base-ref> [<candidate-ref>] [--host <test Mac>|auto]
#          [--tests testLaunch,...] [--metrics launchMs,...] [--force] [--rounds N] [--max-rounds N] [--no-log]
#   <candidate-ref> defaults to HEAD (committed work only; uncommitted changes are not measured).
#   --host     the test Mac for the whole A/B: an alias from PLAIN_BUILD_HOSTS in scripts/local.env
#              (mac1, mac2) or its ssh name (default auto: the one with the most free job slots and
#              the lowest load, picked once at the start; both builds always run on that one).
#              Reports and docs/perf-log.md name it by its alias.
#   (default)  only what the diff can move: nothing (exit 0) when base..candidate changes no app
#              code (simAb.appCode: package sources, Plain/, the extensions, Brand/, Config/,
#              project.yml); only the launch metrics when it changes only simAb.launchOnly code;
#              every simulator metric otherwise. The hitch tests are device only.
#   --tests, --metrics   pick the PerfTests / budget metrics by hand (still exit 0 without app code).
#   --force    measure even when no app code changed (all metrics, or those picked).
#   --dry-run  print what it would measure, and stop.
#   --rounds   rounds of both builds (default simAb.rounds in perf/budgets.json); inconclusive
#              metrics get more rounds, their tests only, up to --max-rounds (simAb.maxRounds).
#   --no-log   leave docs/perf-log.md alone.
#
# What it does: ships both refs' trees (git archive) to <host>:~/plain-lanes/<lane>-ab-<stamp>,
# then two jobs through the shared queue (scripts/lib/plain-remote.zsh): first, in one job slot,
# builds each for testing in Release there in its own derived data (the base comes from the
# host's cache, ~/plain-lanes/.perf-base/<sha>, when the same commit was built with the same
# settings and Xcode before); then, holding both of the host's slots, taken together or not at
# all, so no other queued job shares the host, on the Mac's simulator set's iPhone Duo (reset
# before use) runs the tests in rounds: base then candidate, the order flipped every round.
# It waits for both slots at most simAb.quietWaitSeconds while holding neither, and before each
# run waits for the host's load to drop (simAb.maxLoadPerCore, at most simAb.loadWaitSeconds).
# Past either wait it refuses (exit 3) instead of measuring a busy host. Every step has a time
# limit, and the rounds simAb.deadlineSeconds; the driver stops the remote job and removes its
# folder when it ends, however it ends (the remote --measure shell shuts down its simulator on
# exit, and the next claim reconciles any device left booted by a killed run).
#
# The decision per metric is scripts/lib/perf_ab.py's: per round, the candidate's median minus
# the base's; a Student t interval over the rounds; a margin of max(slack, simAb.minEffect x base).
# Output: the table, results in build/perf-ab/<stamp>/, and two `sim-ab` rows in docs/perf-log.md.
# Exit codes: 0 no metric worse (or no app code changed: nothing measured), 1 a metric worse or
# a test the candidate failed and the base passed, 2 build or setup failure, 3 host busy (refused)
# or past the deadline, 4 a metric still inconclusive after the last round, or a test the base
# failed (no valid baseline).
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
# budgets.json, env.zsh), out/ (logs, samples, the report), dd-base/ dd-cand/ spm/ (build output),
# products-base/ products-cand/ (what the runs use: Build/Products of each build).
if [[ ${1:-} == --build || ${1:-} == --measure ]]; then
  D=${AB_DIR:-}
  [[ -n $D ]] || { print -u2 "perf-ab: AB_DIR is not set"; exit 2; }
  T=$D/tool
  B=$T/budgets.json
  mkdir -p "$D/out" || { print -u2 "perf-ab: failed to create $D/out"; exit 2; }
  cd "$D" || { print -u2 "perf-ab: failed to cd to $D"; exit 2; }
  [[ -f $B ]] || { print -u2 "perf-ab: missing budgets file $B"; exit 2; }
  ab() { jq -e -r ".simAb.$1" "$B"; }

  if [[ $1 == --build ]]; then
    # One slot. Both builds use exactly these settings; they are part of the base cache's key.
    build_args=(build-for-testing -project Plain.xcodeproj -scheme Plain -testPlan Perf -configuration Release
      -destination 'generic/platform=iOS Simulator' ARCHS=arm64)
    build() {  # $1 arm: builds $D/$1 into $D/dd-$1, then products-$1 (an APFS clone, no extra disk)
      if ! (cd $D/$1 && tmo 300 xcodegen generate --quiet && tmo 1800 xcodebuild $build_args \
          -derivedDataPath $D/dd-$1 -clonedSourcePackagesDirPath $D/spm >$D/out/build-$1.log 2>&1); then
        grep -E 'error:' $D/out/build-$1.log | sort -u | head -20 || true
        print -u2 "perf-ab: the $1 build failed or timed out (out/build-$1.log)"
        exit 2
      fi
      cp -Rc $D/dd-$1/Build/Products $D/products-$1 2>/dev/null || cp -R $D/dd-$1/Build/Products $D/products-$1
    }
    # The base build is cached per base commit on this host (~/plain-lanes/.perf-base/<sha>/): many
    # A/Bs measure against the same dev commit. An entry is used only when its key (the commit,
    # these build settings, the Xcode and simulator SDK builds) matches exactly. Least recently
    # used entries go past simAb.baseCacheMB. All cache reads and writes hold its lock.
    cache=$HOME/plain-lanes/.perf-base
    entry=$cache/$AB_BASE_SHA
    key="commit $AB_BASE_SHA
settings ${(j: :)build_args}
$(xcodebuild -version | paste -sd' ' -)
simulator SDK $(xcrun --sdk iphonesimulator --show-sdk-build-version)"
    mkdir -p $cache
    hit=0
    /usr/bin/lockf -k -t 600 $cache/.lock zsh -c '
      [[ -f $1/key.txt && $(<$1/key.txt) == $2 && -n $(print -r -- $1/Products/*.xctestrun(N[1])) ]] || exit 1
      touch $1
      cp -Rc $1/Products $3 2>/dev/null || cp -R $1/Products $3' cache-read $entry "$key" $D/products-base && hit=1
    if (( hit )); then
      echo "== ${AB_HOST:-test Mac}: base ${AB_BASE_SHA[1,8]} from the cache (same commit and build settings); building the candidate (Release, arm64)"
    else
      echo "== ${AB_HOST:-test Mac}: building base and candidate (Release, arm64)"
      build base
      /usr/bin/lockf -k -t 600 $cache/.lock zsh -c '
        entry=$1 key=$2 products=$3 cap_mb=$4
        rm -rf $entry.tmp $entry
        mkdir -p $entry.tmp
        { cp -Rc $products $entry.tmp/Products 2>/dev/null || cp -R $products $entry.tmp/Products; } || { rm -rf $entry.tmp; exit 0; }
        print -r -- $key >$entry.tmp/key.txt
        mv $entry.tmp $entry
        # Least recently used first, never the entry just made.
        for old in ${entry:h}/*(N/Om); do
          (( $(du -sm ${entry:h} | cut -f1) > cap_mb )) || break
          [[ $old == $entry ]] || rm -rf $old
        done' cache-write $entry "$key" $D/products-base $(ab baseCacheMB) || true
    fi
    build cand
    exit 0
  fi

  # --measure: both of the host's slots held (PLAIN_REMOTE_SLOTS=2), so no other queued job runs.
  [[ -f $T/sim.zsh ]] || { print -u2 "perf-ab: missing $T/sim.zsh"; exit 2; }
  source "$T/sim.zsh" || { print -u2 "perf-ab: failed to source $T/sim.zsh"; exit 2; }
  PLAIN_SIM_SET=1 sim_set_claim || { print -u2 "perf-ab: failed to claim simulator set 1"; exit 2; }
  if [[ -n ${PLAIN_SIM_SETS:-} ]]; then
    if [[ ! $PLAIN_SIM_SETS =~ '^[1-9][0-9]*$' ]] || (( PLAIN_SIM_SETS > SIM_SET_MAX )); then
      print -u2 "perf-ab: PLAIN_SIM_SETS must be an integer 1..$SIM_SET_MAX: $PLAIN_SIM_SETS"
      exit 2
    fi
    sim_sets=$PLAIN_SIM_SETS
  else
    sim_sets=$(_sim_set_pin_sets) || { print -u2 "perf-ab: failed to read simulator set count"; exit 2; }
  fi
  if (( sim_sets >= 2 )); then
    sim_set_claim_extra 2 || { print -u2 "perf-ab: failed to claim simulator set 2"; exit 2; }
  fi
  trap sim_set_release_devices EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
  duo_type=com.apple.CoreSimulator.SimDeviceType.iPhone-Duo
  duo_runtime=$(sim_runtime_for $duo_type) || { print -u2 "perf-ab: no runtime for the iPhone Duo"; exit 2; }
  udid=$(sim_set_device $duo_type $duo_runtime) || { print -u2 "perf-ab: failed to resolve iPhone Duo simulator"; exit 2; }
  [[ -n $udid ]] || { print -u2 "perf-ab: empty simulator udid"; exit 2; }
  { print -r -- "$udid" >$D/out/udid; } || { print -u2 "perf-ab: failed to write $D/out/udid"; exit 2; }
  sim_set_reset $udid $duo_runtime || { print -u2 "perf-ab: failed to reset simulator $udid"; exit 2; }
  sim_boot $udid || { print -u2 "perf-ab: failed to boot simulator $udid"; exit 2; }
  runtime=$(_sim_device_runtime "$udid") || { print -u2 "perf-ab: failed to read simulator runtime ($udid)"; exit 2; }
  [[ -n $runtime ]] || { print -u2 "perf-ab: simulator $udid not found in simctl"; exit 2; }
  runtimes_json=$(with_timeout 30 xcrun simctl list runtimes -j) || { print -u2 "perf-ab: failed to list simulator runtimes"; exit 2; }
  os_text=$(jq -e -r --arg id "$runtime" '
    [.runtimes[]
     | select(.identifier == $id and (.version | type == "string" and length > 0) and (.buildversion | type == "string" and length > 0))
     | "iOS \(.version) (\(.buildversion))"][0] // empty
  ' <<<"$runtimes_json") || { print -u2 "perf-ab: failed to resolve simulator runtime OS ($runtime)"; exit 2; }
  [[ -n $os_text ]] || { print -u2 "perf-ab: simulator runtime $runtime not found in simctl runtimes"; exit 2; }
  { print -r -- "$os_text" >$D/out/os.txt; } || { print -u2 "perf-ab: failed to write $D/out/os.txt"; exit 2; }

  ncpu=$(sysctl -n hw.ncpu) && [[ $ncpu =~ '^[1-9][0-9]*$' ]] || { print -u2 "perf-ab: failed to read CPU count"; exit 2; }
  max_load=$(jq -e -r --argjson n "$ncpu" '.simAb.maxLoadPerCore * $n' "$B") && [[ -n $max_load ]] || { print -u2 "perf-ab: failed to read simAb.maxLoadPerCore from $B"; exit 2; }
  load_wait=$(ab loadWaitSeconds) && [[ $load_wait =~ '^[0-9]+$' ]] || { print -u2 "perf-ab: failed to read simAb.loadWaitSeconds from $B"; exit 2; }
  quiet() {  # waits for the 1-minute load to drop under max_load; refuses past load_wait
    local i load_raw load
    for (( i = 0; i <= load_wait / 15; i++ )); do
      load_raw=$(sysctl -n vm.loadavg) || { print -u2 "perf-ab: failed to read vm.loadavg"; exit 2; }
      load=$(awk '{ print $2 }' <<<"$load_raw") || { print -u2 "perf-ab: failed to parse vm.loadavg"; exit 2; }
      [[ $load =~ '^[0-9]+([.][0-9]+)?$' ]] || { print -u2 "perf-ab: invalid vm.loadavg value: '$load'"; exit 2; }
      if (( load < max_load )); then
        { print -r -- "$load" >>"$D/out/loads.txt"; } || { print -u2 "perf-ab: failed to write $D/out/loads.txt"; exit 2; }
        return 0
      fi
      (( i == 0 )) && echo "   load $load, waiting for under $max_load"
      sleep 15
    done
    print -u2 "perf-ab: load stayed over $max_load for $load_wait s; refusing (other work on the host)"
    exit 3
  }

  [[ -n ${AB_METRICS:-} && -n ${AB_TESTS:-} ]] || { print -u2 "perf-ab: AB_METRICS or AB_TESTS is empty"; exit 2; }
  [[ ${AB_ROUNDS:-} =~ '^[1-9][0-9]*$' ]] || { print -u2 "perf-ab: AB_ROUNDS must be a positive integer (got '${AB_ROUNDS:-}')"; exit 2; }
  [[ ${AB_MAX_ROUNDS:-} =~ '^[1-9][0-9]*$' ]] || { print -u2 "perf-ab: AB_MAX_ROUNDS must be a positive integer (got '${AB_MAX_ROUNDS:-}')"; exit 2; }
  typeset -A test_of filter_of scale_of
  for m in ${(f)AB_METRICS}; do
    test_of[$m]=$(jq -e -r --arg m "$m" '.metrics[$m].test' "$B") || { print -u2 "perf-ab: failed to read test for metric $m from $B"; exit 2; }
    filter_of[$m]=$(jq -e -r --arg m "$m" '.metrics[$m].filter' "$B") || { print -u2 "perf-ab: failed to read filter for metric $m from $B"; exit 2; }
    scale_of[$m]=$(jq -e -r --arg m "$m" '.metrics[$m].scale' "$B") || { print -u2 "perf-ab: failed to read scale for metric $m from $B"; exit 2; }
  done
  touch "$D/out/samples.jsonl" "$D/out/failures.txt" || { print -u2 "perf-ab: failed to create output files in $D/out"; exit 2; }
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
    tmo $(( 300 * ${#ran} + 300 )) xcodebuild test-without-building -xctestrun $D/products-$arm/*.xctestrun(N[1]) \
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
# The installed queue (every lane runs the same one), else the repo copy.
QUEUE=$HOME/.claude/scripts/plain-remote.zsh
[[ -f $QUEUE ]] || QUEUE=${0:A:h}/lib/plain-remote.zsh
BUDGETS=perf/budgets.json
LOG=docs/perf-log.md

base_ref="" cand_ref="" host=auto tests_arg="" metrics_arg="" rounds="" max_rounds="" log=1 force=0 dry=0
while (( $# )); do
  case $1 in
    --host) host=$2; shift ;;
    --tests) tests_arg=$2; shift ;;
    --metrics) metrics_arg=$2; shift ;;
    --force) force=1 ;;
    --dry-run) dry=1 ;;
    --rounds) rounds=$2; shift ;;
    --max-rounds) max_rounds=$2; shift ;;
    --no-log) log=0 ;;
    -*) print -u2 "unknown option $1"; exit 2 ;;
    *) if [[ -z $base_ref ]]; then base_ref=$1; elif [[ -z $cand_ref ]]; then cand_ref=$1; else print -u2 "too many refs"; exit 2; fi ;;
  esac
  shift
done
[[ -n $base_ref ]] || { sed -n '6,22p' $SELF | sed 's/^# \{0,1\}//'; exit 2; }
if [[ -z $cand_ref ]]; then
  cand_ref=HEAD
  git diff --quiet HEAD -- . ':!docs/perf-log.md' || echo "note: uncommitted changes are not measured (the candidate is HEAD)"
fi
base_sha=$(git rev-parse --verify "$base_ref^{commit}") || exit 2
cand_sha=$(git rev-parse --verify "$cand_ref^{commit}") || exit 2
rounds=${rounds:-$(jq -r .simAb.rounds $BUDGETS)}
max_rounds=${max_rounds:-$(jq -r .simAb.maxRounds $BUDGETS)}
[[ $rounds == <-> && $max_rounds == <-> ]] && (( rounds >= 2 )) || { print -u2 -- "--rounds must be 2 or more"; exit 2; }
(( max_rounds >= rounds )) || max_rounds=$rounds
if [[ -n ${PLAIN_SIM_RESET:-} ]]; then
  [[ $PLAIN_SIM_RESET == (restore|erase) ]] || {
    print -u2 "perf-ab: PLAIN_SIM_RESET must be restore or erase (got $PLAIN_SIM_RESET)"
    exit 2
  }
fi

# What the diff can move. App code (simAb.appCode) is what goes into the measured app; a diff
# without any measures nothing (exit 0). App code inside simAb.launchOnly can move only the
# metrics marked "launch"; any other app code can move every metric. The diff is the two trees'
# (base..candidate), since those are what the A/B builds. --tests/--metrics pick by hand (after
# the app-code check); --force measures even a diff without app code.
# Prints the paths of $1 (a JSON array of folder prefixes "x/" and exact paths) that $2.. match.
matching() {
  local list=$1 f p; shift
  local -a pats=(${(f)"$(jq -r "${list}[]" $BUDGETS)"})
  for f in "$@"; do
    for p in $pats; do
      if [[ $p == */ && $f == ${p}* ]] || [[ $f == $p ]]; then print -r -- $f; break; fi
    done
  done
}
# A broken list must never read as "no app code": check the lists first.
for l in appCode launchOnly; do
  jq -e ".simAb.$l | type == \"array\" and length > 0" $BUDGETS >/dev/null || { print -u2 "perf-ab: simAb.$l missing in $BUDGETS"; exit 2; }
done
# --no-renames: a moved file counts at both its old and its new path.
changed=(${(f)"$(git diff --no-renames --name-only $base_sha $cand_sha)"}) || exit 2
app=(${(f)"$(matching .simAb.appCode $changed)"})
launch_only=(${(f)"$(matching .simAb.launchOnly $app)"})
interaction=(${app:|launch_only})
if (( ! ${#app} )) && (( ! force )); then
  echo "perf-ab: no app code changed between ${base_sha[1,8]} and ${cand_sha[1,8]} (${#changed} files: tests, scripts, docs); nothing to measure. --force measures anyway."
  perf_tests=(${(M)changed:#PlainUITests/(Perf/PerfTests.swift|Perf.xctestplan)})
  (( ${#perf_tests} )) && echo "note: the perf tests changed (${(j:, :)perf_tests}); the A/B never judges test changes, both builds run their own tests."
  exit 0
fi
metrics=() tests=()
for m in ${(f)"$(jq -r '.metrics | to_entries[] | select(.value.deviceOnly != true) | .key' $BUDGETS)"}; do
  t=$(jq -r --arg m $m '.metrics[$m].test' $BUDGETS); t=${${t#PerfTests/}%\(\)}
  if [[ -n $tests_arg || -n $metrics_arg ]]; then
    (( ${${(s:,:)tests_arg}[(Ie)$t]} || ${${(s:,:)metrics_arg}[(Ie)$m]} )) || continue
  elif (( ${#app} )); then
    [[ $(jq -r --arg m $m '.metrics[$m].launch // false' $BUDGETS) == true ]] || (( ${#interaction} )) || continue
  fi
  metrics+=$m
  (( ${tests[(Ie)$t]} )) || tests+=$t
done
(( ${#tests} )) || { print -u2 "no budgeted simulator metric matches --tests ${tests_arg:--} --metrics ${metrics_arg:--}"; exit 2; }
if [[ -z $tests_arg && -z $metrics_arg ]] && (( ${#app} && ! ${#interaction} )); then
  echo "perf-ab: only launch-path app code changed (${(j:, :)launch_only}); measuring the launch metrics"
fi
(( dry )) && { echo "perf-ab: would measure ${(j:, :)metrics} (tests: ${(j:, :)tests})"; exit 0; }

ssh_opts=(-o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
if [[ $host == auto ]]; then
  # Pick once: the most free slots, then the lowest load per core. The whole A/B stays there.
  best="" best_score=""
  hosts=$(build_hosts) || exit 2
  for pair in ${(f)hosts}; do
    h=${pair#* }
    info=$(ssh $ssh_opts $h 'n=0; for s in 1 2; do /usr/bin/lockf -s -k -t 0 /tmp/plain-sim-$s.lock true && n=$((n+1)); done; echo $n $(/usr/sbin/sysctl -n hw.ncpu) $(/usr/sbin/sysctl -n vm.loadavg | /usr/bin/awk "{print \$2}")' 2>/dev/null) || continue
    score=$(awk -v i="$info" 'BEGIN { split(i, a, " "); printf "%.3f", a[1] * 100 - a[3] / a[2] }')
    if [[ -z $best ]] || (( score > best_score )); then best=${pair%% *} best_score=$score; fi
  done
  [[ -n $best ]] || { print -u2 "no test Mac reachable"; exit 2; }
  host=$best
fi
# host: the test Mac's alias (what reports and the log say); ssh_host: what ssh and the queue get.
resolved=$(build_host $host) || { print -u2 -- "--host must be a test Mac or auto (never this Mac or the device)"; exit 2; }
host=${resolved%% *} ssh_host=${resolved#* }
lane=$(remote_lane)
stamp=$(date +%Y%m%d-%H%M%S)-$$
# Unique per invocation: two A/Bs from one lane never share a folder.
dir=plain-lanes/$lane-ab-$stamp
out=build/perf-ab/$stamp
mkdir -p $out

# Stops the remote job (its processes all carry the folder's path; the [p] keeps the pattern from
# matching this command's own shell), then removes its folder. Safe to run twice. The remote
# --measure shell shuts down its own simulator on exit; a device left booted by a killed run is
# shut down by the next claim.
# The command names the folder only in two pieces, so the pattern never matches its own shell.
pat="[p]${dir#p}/"
cleanup_cmd="b=~/plain-lanes; n=${dir#plain-lanes/}; pkill -f ${(q)pat}tool/perf-ab.sh; sleep 2; pkill -9 -f ${(q)pat} 2>/dev/null; rm -rf \$b/\$n; true"
cleanup() { tmo 300 ssh $ssh_opts $ssh_host "zsh -lc ${(q)cleanup_cmd}" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

echo "== perf A/B on $host: base $base_ref (${base_sha[1,8]}) vs candidate $cand_ref (${cand_sha[1,8]}); tests: ${(j:, :)tests}"
tmo 60 ssh $ssh_opts $ssh_host "mkdir -p ~/$dir/base ~/$dir/cand ~/$dir/tool"
git archive $base_sha | tmo 600 ssh $ssh_opts $ssh_host "tar -x -C ~/$dir/base"
git archive $cand_sha | tmo 600 ssh $ssh_opts $ssh_host "tar -x -C ~/$dir/cand"
{
  print -r -- "export AB_DIR=\$HOME/$dir AB_HOST=$host AB_ROUNDS=$rounds AB_MAX_ROUNDS=$max_rounds AB_BASE_SHA=$base_sha"
  print -r -- "export AB_TESTS=${(q)${(j: :)tests}} AB_METRICS=${(q)${(F)metrics}}"
  if [[ -n ${PLAIN_SIM_RESET:-} ]]; then
    print -r -- "export PLAIN_SIM_RESET=$PLAIN_SIM_RESET"
  fi
} >$out/env.zsh
tmo 120 scp -q -o ConnectTimeout=10 scripts/lib/perf_ab.py scripts/lib/sim.zsh $BUDGETS $out/env.zsh $ssh_host:$dir/tool/
tmo 120 scp -q -o ConnectTimeout=10 $SELF $ssh_host:$dir/tool/perf-ab.sh

# Two jobs through the shared queue (scripts/lib/plain-remote.zsh, no sync: the trees are
# already there). 1: the builds, in one slot like any job. 2: the rounds, in both of the host's
# slots, taken together or not at all, so no neighbor job runs while it measures and the A/B
# never holds one slot idle while it waits for the other. Each waits for its slot(s) at most
# PLAIN_AB_WAIT (builds) or simAb.quietWaitSeconds (rounds) holding nothing, then refuses (exit 3;
# run it again later: the base build stays cached). PLAIN_PRIORITY=1 drains the host for it.
wait_limit=${PLAIN_AB_WAIT:-3600}
deadline=$(jq -r .simAb.deadlineSeconds $BUDGETS)
phase() {  # $1 slots, $2 wait limit, $3 time limit once running, $4 --build|--measure
  local r=0 kind=sim
  # The builds start no simulator (a build job, PLAIN_REMOTE_KIND); the rounds hold the whole host.
  [[ $4 == --build ]] && kind=build
  PLAIN_REMOTE_KIND=$kind PLAIN_REMOTE_SYNC=0 PLAIN_REMOTE_SLOTS=$1 PLAIN_REMOTE_WAIT=$2 tmo $(( $2 + $3 + 300 )) zsh $QUEUE $ssh_host $lane \
    "perl -e 'alarm shift; exec @ARGV' $3 zsh -c '. \$HOME/$dir/tool/env.zsh; zsh \$HOME/$dir/tool/perf-ab.sh $4'" || r=$?
  (( r == 75 )) && { print -u2 "perf-ab: no free slot${${1:#1}:+s (both)} on $host within $2 s; refusing (run it again later)"; return 3; }
  (( r == 124 || r == 137 || r == 142 )) && { print -u2 "perf-ab: past the $3 s time limit; stopped"; return 3; }
  return $r
}
r=0
phase 1 $wait_limit 3600 --build || r=$?
(( r )) || phase 2 $(jq -r .simAb.quietWaitSeconds $BUDGETS) $deadline --measure || r=$?
tmo 600 rsync -az -e "ssh ${ssh_opts[*]}" --exclude '*.xcresult' "$ssh_host:$dir/out/" $out/ 2>/dev/null || true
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
