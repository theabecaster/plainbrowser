#!/bin/zsh
# Run the perf tests (PlainUITests/Perf.xctestplan, Release build, no coverage), record the numbers in
# docs/perf-log.md, and fail on a breach.
#
# Usage: scripts/perf-gate.sh [--sim | --device]
#   --sim (default)  On the <prefix>-perf-duo simulator (iPhone Duo; prefix PLAIN_SIM_PREFIX, default
#                    `plain-<lane>`, PLAIN_LANE or the checkout's folder name). Shut down afterwards, and deleted when this run created it. Fails on a test failure, or when a metric is more than
#                    simRegressionTolerance (perf/budgets.json) worse than the previous `sim` row.
#                    Metrics marked deviceOnly (the hitch ratios: XCTHitchMetric reports nothing on a
#                    simulator) read n/a. PLAIN_PERF_SIM_DEVICE=<device type> (for example
#                    iPad-Pro-13-inch-M5-12GB) runs on that simulator instead (<prefix>-perf-ipad, the
#                    iOS 27.2 runtime) and logs the row as `sim-ipad`, compared only with earlier
#                    `sim-ipad` rows.
#   --device         On the device from PLAIN_DEVICE or scripts/local.env (also:
#                    PLAIN_PERF_TARGET=device). Fails on a test failure, when a metric reaches its
#                    `fail` budget, or on the ratchet: a metric more than ratchet.tolerance (plus its
#                    `slack`) worse than its best value in the last ratchet.window passing device rows.
#                    A metric whose iterations spread more than ratchet.rsdLimit (relative standard
#                    deviation) has its test rerun once, and the rerun's numbers count, unless its
#                    standard deviation is under ratchet.rerunFloorSlacks times its `slack`.
#
# Both compare only with rows of the same OS build (the device's iOS, or the simulator runtime's):
# an OS update starts a fresh baseline, and the `fail` budgets hold on every OS.
#
# Metrics are the median of each test's iterations. Every run appends one row to
# docs/perf-log.md with the date, git SHA, target and OS build, pass or fail. The metrics, their tests and
# their log columns come from perf/budgets.json, in its order; the log's header must match.
# Exit codes: 0 pass, 1 breach/regression/test failure, 2 device locked or unreachable.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

MODE=${PLAIN_PERF_TARGET:-sim}
case "${1:-}" in
  --device) MODE=device ;;
  --sim) MODE=sim ;;
  "") ;;
  *) print -u2 "usage: scripts/perf-gate.sh [--sim | --device]"; exit 1 ;;
esac

BUDGETS=perf/budgets.json
LOG=docs/perf-log.md
METRICS=(${(f)"$(jq -r '.metrics | keys_unsorted[]' $BUDGETS)"})
SIM_NAME=${PLAIN_SIM_PREFIX:-plain-${${PLAIN_LANE:-${ROOT:t}}//[^A-Za-z0-9._-]/-}}-perf-duo
SIM_TYPE=com.apple.CoreSimulator.SimDeviceType.iPhone-Duo
SIM_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4
SIM_TARGET=sim
if [[ -n ${PLAIN_PERF_SIM_DEVICE:-} ]]; then
  SIM_NAME=${PLAIN_SIM_PREFIX:-plain-${${PLAIN_LANE:-${ROOT:t}}//[^A-Za-z0-9._-]/-}}-perf-ipad
  SIM_TYPE=com.apple.CoreSimulator.SimDeviceType.$PLAIN_PERF_SIM_DEVICE
  SIM_RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-2
  SIM_TARGET=sim-ipad
fi

budget() { jq -r --arg m $1 ".metrics[\$m].$2 // empty" $BUDGETS; }  # $1 metric, $2 field

# The log's table header, from the metrics' columns. Checked before anything runs.
header="| Date | SHA | Target |"
for m in $METRICS; do header+=" $(budget $m column) |"; done
header+=" OS | Result |"
if [[ "$(grep -m1 '^| Date |' $LOG)" != "$header" ]]; then
  print -u2 "$LOG's table header does not match the metrics in $BUDGETS. Expected:"
  print -u2 "$header"
  exit 1
fi

# Every perf launch must use throwaway state: the phone is the owner's own. Refuse otherwise.
scripts/lib/check-isolation.zsh

extra=()
if [[ $MODE == device ]]; then
  require_device
  check_device_unlocked || exit 2
  destination="id=$PLAIN_DEVICE"
  # Device runs build "Plain Dev" (dev bundle id), beside the TestFlight app, never over it.
  extra=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration PLAIN_BUNDLE_SUFFIX=.dev "PLAIN_DISPLAY_SUFFIX= Dev")
else
  [[ $SIM_NAME == plain-* ]] || { print -u2 "PLAIN_SIM_PREFIX must start with plain"; exit 1; }
  udid=$(xcrun simctl list devices -j | jq -r --arg n $SIM_NAME '[.devices[][] | select(.name == $n)][0].udid // empty')
  created_sim=0
  if [[ -z "$udid" ]]; then
    udid=$(xcrun simctl create $SIM_NAME $SIM_TYPE $SIM_RUNTIME)
    created_sim=1
  fi
  destination="id=$udid"
  trap 'xcrun simctl shutdown "$udid" 2>/dev/null || true; (( created_sim )) && xcrun simctl delete "$udid" 2>/dev/null || true' EXIT
fi

# The OS build the run measures on ("iOS 27.3 (24D…)"): the device's, or the simulator runtime's.
# Logged in each row; the ratchet and the simulator check compare only rows of the same build, so
# an OS update starts a fresh baseline (docs/decisions.md, "Launch: the first-frame trims, and a
# ratchet per OS build").
if [[ $MODE == device ]]; then
  os_build=$(xcrun devicectl device info details --device "$PLAIN_DEVICE" --timeout 30 -q -j - 2>/dev/null \
    | jq -r '.result.deviceProperties | select(.osVersionNumber != null) | "iOS \(.osVersionNumber) (\(.osBuildUpdate // "?"))"' 2>/dev/null || true)
else
  # The runtime of the simulator this run uses (an existing one may have another than SIM_RUNTIME).
  runtime=$(xcrun simctl list devices -j | jq -r --arg u $udid \
    '[.devices | to_entries[] | select(any(.value[]; .udid == $u)) | .key][0] // empty' 2>/dev/null || true)
  os_build=$(xcrun simctl list runtimes -j | jq -r --arg id ${runtime:-$SIM_RUNTIME} \
    '.runtimes[] | select(.identifier == $id) | "iOS \(.version) (\(.buildversion))"' 2>/dev/null || true)
fi
[[ -n $os_build ]] || os_build="iOS unknown"

sha=$(git rev-parse --short HEAD)
git diff --quiet HEAD -- . ':!docs/perf-log.md' || sha="$sha-dirty"
stamp=$(date +%Y%m%d-%H%M%S)
result=build/perf/$stamp-$MODE.xcresult
mkdir -p build/perf

run_tests() {  # $1 action (test | test-without-building), $2 result bundle, $3 log, then -only-testing flags
  local action=$1 bundle=$2 log=$3
  shift 3
  xcodebuild -project Plain.xcodeproj -scheme Plain -testPlan Perf -configuration Release \
    -destination "$destination" -derivedDataPath build/perf/dd -resultBundlePath $bundle $extra "$@" \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 600 \
    -enableCodeCoverage NO $action > $log 2>&1
}

echo "== perf tests on $MODE ($destination, $os_build), Release; load average $(sysctl -n vm.loadavg)"
xcodegen generate --quiet
tests_ok=1
run_tests test $result build/perf/$stamp.log || tests_ok=0
if [[ ! -d $result ]]; then
  grep -E 'error:' build/perf/$stamp.log | sort -u | head -20 || true
  print -u2 "no test results; log: build/perf/$stamp.log"
  exit 1
fi

# A result bundle's metrics as JSON; an empty list when it can't be read.
metrics_json() { xcrun xcresulttool get test-results metrics --path $1 2>/dev/null || print -r -- '[]'; }

# "<median> <rsd> <sd>" of a metric's iterations, in the budget's units (ms, ms/s, MB); "— — —"
# when it recorded nothing or could not be read. SD is the sample standard deviation, RSD is SD
# over the mean, in %.
measure() {  # $1 metric, $2 the bundle's metrics JSON
  local out
  out=$(jq -r --arg t "$(budget $1 test)" --argjson k "$(budget $1 scale)" "
    [.[] | select(.testIdentifier | startswith(\$t)) | .testRuns[].metrics[] | select($(budget $1 filter))][0].measurements
    | if . == null or length == 0 then \"— — —\"
      else (map(. * \$k) | sort) as \$s | (\$s | length) as \$n | (\$s | add / \$n) as \$mean
        | (if \$n < 2 then 0 else (\$s | map((. - \$mean) * (. - \$mean)) | add) / (\$n - 1) | sqrt end) as \$sd
        | (if \$mean == 0 then 0 else \$sd / \$mean * 100 end) as \$rsd
        | \"\(\$s[\$n / 2 | floor] * 10 | round / 10) \(\$rsd * 1000 | round / 1000) \(\$sd * 1000 | round / 1000)\" end" <<<"$2" 2>/dev/null) || out="— — —"
  [[ $out == <->(|.<->)\ <->(|.<->)\ <->(|.<->) ]] || out="— — —"
  print -r -- $out
}
failures=()
typeset -A value rsd sd
json=$(metrics_json $result)
# The report-only lines below read the first run: a rerun holds only the noisy tests.
first_json=$json
for m in $METRICS; do
  read -r v r d <<<"$(measure $m $json)"
  value[$m]=$v; rsd[$m]=$r; sd[$m]=$d
done

# Device: a test whose metric spread more than rsdLimit runs once more, and its rerun counts. A
# rerun that measures nothing fails the gate rather than keeping the noisy value. A spread whose
# SD is under rerunFloorSlacks x the metric's slack is not rerun, whatever its RSD: a tiny median's
# jitter reads as a large RSD but stays inside the noise the ratchet already allows.
if [[ $MODE == device ]]; then
  rsd_limit=$(jq -r '.ratchet.rsdLimit * 100' $BUDGETS)
  floor_slacks=$(jq -r '.ratchet.rerunFloorSlacks' $BUDGETS)
  typeset -U noisy_tests=()
  for m in $METRICS; do
    [[ ${value[$m]} != "—" ]] || continue
    (( ${rsd[$m]} > rsd_limit )) || continue
    if (( ${sd[$m]} < floor_slacks * $(budget $m slack) )); then
      echo "== not rerunning $m: RSD ${rsd[$m]}% but SD ${sd[$m]} is under ${floor_slacks} x slack $(budget $m slack)"
      continue
    fi
    noisy_tests+=$(budget $m test)
  done
  if (( ${#noisy_tests} )); then
    echo "== rerunning (RSD over ${rsd_limit}%): ${(j:, :)noisy_tests}"
    only=()
    for t in $noisy_tests; do only+=(-only-testing:PlainUITests/${t%\(\)}); done
    rerun=build/perf/$stamp-$MODE-rerun.xcresult
    run_tests test-without-building $rerun build/perf/$stamp-rerun.log $only || tests_ok=0
    if [[ -d $rerun ]]; then json=$(metrics_json $rerun); else json='[]'; fi
    for m in $METRICS; do
      (( ${noisy_tests[(Ie)$(budget $m test)]} )) || continue
      read -r v r d <<<"$(measure $m $json)"
      if [[ $v == "—" ]]; then
        failures+="$m: the rerun recorded no measurement (log: build/perf/$stamp-rerun.log)"
      else
        value[$m]=$v; rsd[$m]=$r; sd[$m]=$d
      fi
    done
  fi
fi

# A logged row's cells by the header's column names. Rows from before a column hold the result
# (or nothing) there, which is not a number, so that metric has no value in them.
typeset -A col_index
cols=("${(@s:|:)header}")
for i in {1..${#cols}}; do col_index[${${cols[$i]## }%% }]=$i; done
cell() {  # $1 row, $2 metric: the row's value for the metric, or empty
  local cells=("${(@s:|:)1}")
  local c=${cells[${col_index[$(budget $2 column)]}]:-}
  c=${c// /}
  [[ $c == <->(|.<->) ]] && print -r -- $c
  return 0
}
row_os() {  # $1 row: its OS cell ("iOS …"), found by content, or empty (rows from before the column)
  local c
  for c in "${(@s:|:)1}"; do
    c=${c## }; c=${c%% }
    [[ $c == iOS\ * ]] && { print -r -- $c; return 0; }
  done
  return 0
}
log_rows() {  # $1 target: that target's rows on this run's OS build, oldest first
  local row
  { grep -E '^\| [0-9]{4}-' $LOG || true; } | awk -F'|' -v t=$1 '$4 == " " t " "' | while IFS= read -r row; do
    if [[ $(row_os "$row") == "$os_build" ]]; then print -r -- "$row"; fi
  done
  return 0
}

# Sim: the previous sim row. Device: the last `window` passing device rows (the result cell, the
# row's last, starts with "pass"). Both on this OS build only: an unknown build ("iOS unknown")
# compares only with rows that could not read theirs either.
typeset -A previous best
if [[ $MODE == sim ]]; then
  last=$(log_rows $SIM_TARGET | tail -1)
  [[ -n "$last" ]] && for m in $METRICS; do previous[$m]=$(cell "$last" $m); done
else
  window=$(jq -r .ratchet.window $BUDGETS)
  passing=(${(f)"$(log_rows device | awk -F'|' '{ r = $(NF-1); gsub(/^ +/, "", r); if (r ~ /^pass/) print }' | tail -$window)"})
  for m in $METRICS; do
    for row in $passing; do
      v=$(cell "$row" $m)
      [[ -z $v ]] && continue
      if [[ -z ${best[$m]:-} ]] || (( v < ${best[$m]} )); then best[$m]=$v; fi
    done
  done
fi

(( tests_ok )) || failures+="tests failed (log: build/perf/$stamp.log)"
sim_tolerance=$(jq -r .simRegressionTolerance $BUDGETS)
ratchet_tolerance=$(jq -r .ratchet.tolerance $BUDGETS)
for m in $METRICS; do
  v=${value[$m]}
  label=$(budget $m label)
  line=$(printf '%-44s %8s' "$label" "$v")
  [[ $v != "—" ]] && line+=$(printf "  RSD %4.1f%%" ${rsd[$m]})
  if [[ $v == "—" && $MODE == sim && $(budget $m deviceOnly) == true ]]; then
    # XCTHitchMetric reports nothing on a simulator (Xcode 27.2); the device measures it.
    value[$m]="n/a"
    line=$(printf '%-44s %8s' "$label" "n/a")"   (device only)"
  elif [[ $v == "—" ]]; then
    # Why: the test's first failure lines from the run's log (a device run's cause is there only).
    t=$(budget $m test); t=${${t#*/}%\(\)}
    why=$(grep -hE "error: -\[PlainUITests\.PerfTests $t\] : " build/perf/$stamp*.log 2>/dev/null | sed -E 's/.*\] : //' | sort -u | head -2 | tr '\n' ';' || true)
    failures+="$m: no measurement${why:+ ($why)}"
  elif [[ $MODE == device ]]; then
    fail=$(budget $m fail)
    target=$(budget $m target)
    line+="   target $target, fail at $fail"
    (( v >= fail )) && failures+="$m $v ≥ fail budget $fail"
    if [[ -n ${best[$m]:-} ]]; then
      b=${best[$m]}
      slack=$(budget $m slack)
      limit=$(( b + (b * ratchet_tolerance > slack ? b * ratchet_tolerance : slack) ))
      line+=$(printf ', best %s, ratchet limit %.1f' $b $limit)
      (( v > limit )) && failures+="$m $v regressed past $(printf %.1f $limit) (best of the last $window passing device rows: $b)"
    else
      line+=", no passing device row on $os_build yet"
    fi
  else
    p=${previous[$m]:-}
    if [[ -n $p ]]; then
      limit=$(( p * (1 + sim_tolerance) ))
      line+=$(printf '   previous sim %s, limit %.1f' $p $limit)
      (( v > limit )) && failures+="$m $v regressed more than $(printf %.0f $(( sim_tolerance * 100 )))% from $p"
    else
      line+="   (no previous sim value on $os_build)"
    fi
  fi
  echo $line
done

# Report only, not budgeted: the parts before the keyboard rises, and the perf reference (a bare
# UIKit screen: the floor for launch, focus, a keystroke and memory on this device) when the run
# asked for it with TEST_RUNNER_PLAIN_PERF_REFERENCE=1 (docs/research/perf-pass-3.md).
jq -r '.[] | .testIdentifier as $t | select($t | test("testReference|testAddressBarFocus|testNewTabToSearchField|LeanField"))
  | .testRuns[].metrics[] | select(.identifier | test("[kK]eyboardStart|reference|launch|physical_absolute"))
  | (.measurements | sort) as $s | select($s | length > 0) | $s[$s | length / 2 | floor] as $m
  | (if (.identifier | test("physical")) then "\($m / 1024 * 10 | round / 10) MB" else "\($m * 10000 | round / 10) ms" end) as $v
  | "  \($t | sub("^PerfTests/"; "") | sub("\\(\\)$"; "")) \(.identifier | sub(".*OSSignpost-"; "") | sub("\\.duration$"; "") | sub(".*\\.plainbrowser\\."; "")): \($v)"' \
  <<<"$first_json" 2>/dev/null | sort -u | { IFS= read -r first && { echo "== report only (not budgeted)"; echo "$first"; cat; } } || true

verdict=pass
(( ${#failures} == 0 )) || verdict=FAIL
row="| $(date +%Y-%m-%d\ %H:%M) | $sha | ${${MODE:#sim}:-$SIM_TARGET} |"
for m in $METRICS; do row+=" ${value[$m]} |"; done
echo "$row $os_build | $verdict |" >> $LOG
echo "logged to $LOG; results: $result"

if (( ${#failures} )); then
  for f in $failures; do print -u2 "FAIL: $f"; done
  exit 1
fi
echo "perf gate passed ($MODE)"
