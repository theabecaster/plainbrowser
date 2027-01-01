#!/bin/zsh
# Runs Plain's tests on the Mac it runs on. Agents don't call it directly: scripts/check.sh picks
# the tests for a change and runs this on a test Mac through the job queue (docs/testing.md).
#
#   scripts/test.sh [--swift all|none|<Target,...>] [--package-ios all|none|<Target,...>]
#                   [--plan <name>] [--only <id>]... [--skip <id>]... [--devices duo,17,ipad]
#                   [--no-ui] [--no-retry] [--slow]
#
#   --swift         `swift test` for PlainKit on macOS: every test target (default), none, or these
#                   targets only (--filter '^(A|B)\.').
#   --package-ios   PlainKit's tests on the first device's simulator (`xcodebuild test -scheme
#                   PlainKit-Package`): the tests behind #if canImport(UIKit) / os(iOS) run only
#                   there. Default none.
#   --plan          the test plan for the UI run (default Smoke, the full UI suite). Check is the
#                   end-to-end set, Wide the tests that need a window at least 600 pt wide.
#   --only, --skip  -only-testing / -skip-testing ids (PlainUITests/Class[/test], PlainTests).
#   --devices       simulators, one after another (default duo,17): duo (iPhone Duo, closed),
#                   17 (iPhone 17), ipad (iPad Pro 13-inch, for the Wide plan).
#   --no-ui         package tests only.
#   --no-retry      no second try for failed tests.
#   --slow          PLAIN_SLOW_TESTS=1: the long sweeps that run nightly (docs/testing.md).
#
# With no options it does what it always did: all of `swift test`, then the Smoke plan on the
# iPhone Duo and iPhone 17 simulators.
# Simulators come from this Mac's simulator set (scripts/lib/sim.zsh): the run claims one set,
# resets each device it uses to its saved clean copy before booting it, and on exit shuts it down and puts it back.
# Nothing is deleted, and no plain-<lane> simulators are created. Each test is capped by XCTest's
# execution time allowance.
# Failed tests run once more, alone. A test that passes the second time is FLAKY: it is reported
# and logged (build/test/flaky.txt), never silently green. One that fails twice is a failure.
# Output: a line per step in build/test/summary.txt (also printed); logs and result bundles in
# build/test/. Exit status 0 only when nothing failed.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"
source "${0:A:h}/lib/system-stall.zsh"

swift=all pkg_ios=none plan=Smoke ui=1 retry=1 slow=0 planned=0
only=() skip=() devices=(duo 17)
while (( $# )); do
  case $1 in
    --swift) swift=$2; shift ;;
    --package-ios) pkg_ios=$2; shift ;;
    --plan) plan=$2 planned=1; shift ;;
    --only) only+=("-only-testing:$2"); shift ;;
    --skip) skip+=("-skip-testing:$2"); shift ;;
    --devices) devices=(${(s:,:)2}); shift ;;
    --no-ui) ui=0 ;;
    --no-retry) retry=0 ;;
    --slow) slow=1 ;;
    -h|--help) sed -n '2,31p' $0; exit 0 ;;
    *) print -u2 "test.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done
# Chosen package tests with nothing said of the UI meant the whole Smoke plan too: twice it held a
# test Mac for an hour before anyone saw it (2026-12-23).
if (( ui && ! planned && ! ${#only} )) && [[ $pkg_ios != (none|all) ]]; then
  print -u2 "test.sh: --package-ios $pkg_ios would also run the whole Smoke plan. Add --no-ui, or name the UI tests (--only, --plan)."
  exit 2
fi
[[ -f PlainUITests/$plan.xctestplan ]] || { print -u2 "test.sh: no plan PlainUITests/$plan.xctestplan"; exit 2; }
(( slow )) && export PLAIN_SLOW_TESTS=1 TEST_RUNNER_PLAIN_SLOW_TESTS=1
# Swift Testing starts every test of a target at once by default. FeatureUITests share one main
# actor, so the product's own time limits run out in tests with no fault; WebEngine's web views and
# servers starve each other. One per core, at most 8: every target on the simulator (TEST_RUNNER_),
# and FeatureUITests alone on the Mac, where MessagesTests mostly wait and take half as long again
# under it.
cores=$(sysctl -n hw.ncpu)
test_width=${PLAIN_TEST_WIDTH:-$(( cores < 8 ? cores : 8 ))}
export TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$test_width

typeset -A TYPES=(
  duo  "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
  17   "com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-27-2"
  ipad "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB com.apple.CoreSimulator.SimRuntime.iOS-27-2"
)
for d in $devices; do [[ -n ${TYPES[$d]:-} ]] || { print -u2 "test.sh: unknown device $d (duo, 17, ipad)"; exit 2; }; done

mkdir -p build/test
summary=build/test/summary.txt
note() { print -r -- "$*" | tee -a $summary; }
failed=0
results=$ROOT/scripts/lib/test_results.py
crashes=$ROOT/scripts/lib/test_crashes.py

# Discovers every *CostTests suite or class under Packages/PlainKit/Tests/<Target>/, printing
# "<Target>/<Suite>" per line. Used by both package phases so cost suites run isolated after the rest.
cost_suites() {
  local base=${1:-Packages/PlainKit/Tests}
  base=${base%/}
  local -a files=("$base"/*/**/*CostTests.swift(N))
  (( ${#files} )) || return 0
  perl -e '
    my $base = shift;
    my %seen;
    for my $f (@ARGV) {
      open my $h, "<", $f or die "cost_suites: cannot read $f: $!\n";
      local $/; my $s = <$h> // "";
      my $rel = substr($f, length($base) + 1);
      my ($target) = split m{/}, $rel;
      # Strip strings and comments before attributes so quotes/comments never confuse the match.
      $s =~ s{"""[\s\S]*?"""|"(?:[^"\\\n]|\\.)*"|//[^\n]*|/\*[\s\S]*?\*/}{ }g;
      $s =~ s{(?<![\w.])\@[A-Za-z_][\w.]*(?:[ \t]*(?<p>\((?:[^()]++|(?&p))*\)))?}{ }g;
      while ($s =~ /(?:^|[;\n{}])[ \t]*(?:(?:public|package|internal|fileprivate|private|open|final|nonisolated|indirect)\s+)*(?:struct|class|actor)\s+([A-Za-z_]\w*CostTests)\b/g) {
        $seen{"$target/$1"} = 1;
      }
    }
    print "$_\n" for sort keys %seen;
  ' "$base" "${files[@]}"
}

if [[ $pkg_ios != none ]] || (( ui )); then
  sim_set_claim
  trap sim_set_release_devices EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
fi

typeset -A sim_udids sim_names
# Sets udid and simname for <key> from the claimed set, resetting the device on first use.
sim_for() {
  local key=$1 type runtime
  read -r type runtime <<<"${TYPES[$key]}"
  if [[ -z ${sim_udids[$key]:-} ]]; then
    sim_udids[$key]=$(sim_set_device "$type" "$runtime") || exit 1
    sim_names[$key]=$(sim_set_name "$SIM_SET" "$type") || exit 1
    sim_set_reset "${sim_udids[$key]}" "$runtime" || exit 1
  fi
  udid=${sim_udids[$key]}
  simname=${sim_names[$key]}
}

# Every UI test launch must use throwaway state, wherever it runs. Refuse otherwise.
scripts/lib/check-isolation.zsh

all_cost_suites=()
if [[ $swift != none || $pkg_ios != none ]]; then
  cost_out=$(cost_suites)
  all_cost_suites=(${(f)cost_out})
fi

swift_list() {
  # The list can fail on a loaded Mac (batch of 2026-12-09: an empty list): once more, and its
  # errors kept in the list log.
  local list=$1 list_log=$2 try
  for try in 1 2; do
    (cd Packages/PlainKit && swift test list --skip-build 2>>"$ROOT/$list_log") > "$list" \
      && [[ -s $list ]] && return 0
  done
  return 1
}

# True when the swift test run ended every test its filter selects (none were cut off by a
# crash): a second try of the failures alone is fair only then. Prints the counts. A failed test
# never stops the run: SwiftPM runs each target's bundle to its end, then the next. Swift
# Testing's cases come from its xUnit file, XCTest's from the log (SwiftPM 6.4 writes no XCTest
# xUnit file); counting both against the whole list read every failure as a stopped run, so no
# failure ever got its second try (lane flaky-load, 2026-12-09).
swift_complete() {
  local list=$1 list_log=$2 filter_pat=$3 skip_pat=$4 log=$5; shift 5
  swift_list "$list" "$list_log" || return 1
  local -a skip_args=()
  [[ -n $skip_pat ]] && skip_args=(--skip "$skip_pat")
  python3 $results swift-complete "${skip_args[@]}" "$list" "${filter_pat:-.}" "$log" "$@"
}

# run_swift_tests <label> <base> <filter pattern> <skip pattern> [swift test args...]: one `swift test` invocation
# (output under build/test/<base>.*), completeness check, second try for failures, and summary.
run_swift_tests() {
  local label=$1 base=$2 filter_pat=$3 skip_pat=$4; shift 4
  local log=build/test/$base.log list=build/test/${base}-list.txt list_log=build/test/${base}-list.log
  local rerun_dir=build/test/${base}-rerun rerun_log=build/test/${base}-rerun.log
  local -a args=("$@") xmls=() skipped=() fails=() again=()
  local run bad out= counts total_n kept_n rerun_rc=0
  [[ -n $filter_pat ]] && args+=(--filter "$filter_pat")
  [[ -n $skip_pat ]] && args+=(--skip "$skip_pat")
  rm -f build/test/${base}*.xml(N) "$list_log"
  if (cd Packages/PlainKit && swift test "${args[@]}" --xunit-output "$ROOT/build/test/$base.xml") > "$log" 2>&1; then
    xmls=(build/test/${base}*.xml(N))
    read run bad <<<"$(python3 $results swift-count "$log" "${xmls[@]}")"
    # A clean exit is a pass only when every test the filter selects was reached: a filter that
    # matches nothing, or a run cut short, ends cleanly too.
    if ! out=$(python3 $results swift-skipped "$log" "${xmls[@]}"); then
      failed=1
      note "FAIL $label: $run tests ended, but which of them skipped could not be read ($log)"
    elif skipped=(${(f)out}); (( ${run:-0} == 0 )); then
      # If --skip excluded every macOS test the filter selects (a target holding only cost
      # suites), the cost run below executes them; any other 0-test run is a failure.
      if [[ -n $skip_pat ]] && swift_list "$list" "$list_log" \
          && total_n=$(python3 $results swift-listed "$list" "${filter_pat:-.}") \
          && kept_n=$(python3 $results swift-listed --skip "$skip_pat" "$list" "${filter_pat:-.}") \
          && (( total_n > 0 && kept_n == 0 )); then
        :
      else
        failed=1
        note "FAIL $label: no test ran ($log)"
      fi
    elif ! counts=$(swift_complete "$list" "$list_log" "$filter_pat" "$skip_pat" "$log" "${xmls[@]}"); then
      failed=1
      note "FAIL $label: $(( run - ${#skipped} )) passed, ${#skipped} skipped, but not every test the filter selects was reached (${counts:-no list}; $log)"
    elif (( ${#skipped} >= run )); then
      # Every test asked skipped itself: not a failure, never a pass; named.
      note "SKIPPED $label: all $run tests skipped themselves ($log)"
      print -l -- ${skipped/#/  } | tee -a $summary
    else
      note "PASS $label: $(( run - ${#skipped} )) tests${skipped:+, ${#skipped} skipped}"
    fi
  else
    xmls=(build/test/${base}*.xml(N))
    fails=(${(f)"$(python3 $results swift-failed "$log" "${xmls[@]}" || true)"})
    if (( ! ${#fails} )); then
      failed=1
      note "FAIL $label: no test failed, so the build or the runner did ($log)"
      grep -E 'error:' "$log" | sort -u | head -15 || true
    elif (( retry )) && python3 $results swift-crashed "$log"; then
      failed=1
      note "FAIL $label: ${#fails} failed, and a test process crashed ($log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    elif ! counts=$(swift_complete "$list" "$list_log" "$filter_pat" "$skip_pat" "$log" "${xmls[@]}"); then
      failed=1
      note "FAIL $label: ${#fails} failed, and the run stopped before every test ran (${counts:-no list}; $log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    elif (( retry )); then
      rm -rf "$rerun_dir" && mkdir -p "$rerun_dir"
      rerun_rc=0
      # Each id whole: a Swift Testing id goes on with its source location ("/File.swift:12:6"),
      # so the pattern ends at a slash or the end, never at the end alone.
      (cd Packages/PlainKit && swift test --skip-build "$@" --filter "^(${(j:|:)fails})(/|\$)" \
        --xunit-output "$ROOT/$rerun_dir/$base.xml") > "$rerun_log" 2>&1 || rerun_rc=$?
      # FLAKY only when the second run ended cleanly and every failed test passed in it (not
      # skipped, not missing).
      print -rl -- $fails > "$rerun_dir/ids.txt"
      # A second try whose results cannot be read passed nothing: every asked test stays failed.
      if ! out=$(python3 $results swift-unpassed "$rerun_dir/ids.txt" "$rerun_log" "$rerun_dir"/${base}*.xml(N)); then
        out=${(F)fails}
      fi
      again=(${(f)out})
      if (( rerun_rc || ${#again} )); then
        failed=1
        note "FAIL $label: ${#fails} failed, ${#again} again on a second try ($log)"
        print -l -- ${${again:-$fails}/#/  } | sed 's/\\//g' | tee -a $summary
      else
        note "FLAKY $label: ${#fails} failed, then passed alone ($log)"
        print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
        print -l -- $fails | sed 's/\\//g; s/^/swift /' >> build/test/flaky.txt
      fi
    else
      failed=1
      note "FAIL $label: ${#fails} failed ($log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    fi
  fi
}

# --- swift test (macOS) ---
if [[ $swift != none ]]; then
  filter_pat=""
  swift_targets=()
  if [[ $swift != all ]]; then
    swift_targets=(${(s:,:)swift})
    filter_pat="^(${(j:|:)swift_targets})\\."
  fi
  swift_cost=()
  for s in $all_cost_suites; do
    if [[ $swift == all ]] || (( ${swift_targets[(Ie)${s%%/*}]} )); then
      swift_cost+=$s
    fi
  done
  cost_pat=""
  if (( ${#swift_cost} )); then
    swift_cost_pats=()
    for s in $swift_cost; do swift_cost_pats+=("${s%%/*}\\.${s#*/}"); done
    cost_pat="^(${(j:|:)swift_cost_pats})(/|\$)"
  fi
  # Clean every swift*.xml up front so a stale swift-cost*.xml never enters the main run's glob.
  rm -f build/test/swift*.xml(N) build/test/swift-list.log build/test/swift-cost-list.log
  # FeatureUITests go in a run of their own, with a limit on tests at a time (`test_width`).
  capped=FeatureUITests
  if [[ $swift == $capped ]]; then
    SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$test_width run_swift_tests "swift test ($swift)" swift "$filter_pat" "$cost_pat"
  elif [[ $swift == all ]] || (( ${swift_targets[(Ie)$capped]} )); then
    run_swift_tests "swift test ($swift, without $capped)" swift "$filter_pat" "${cost_pat:+$cost_pat|}^$capped\\."
    SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$test_width run_swift_tests "swift test ($capped)" swift-capped "^$capped\\." "$cost_pat"
  else
    run_swift_tests "swift test ($swift)" swift "$filter_pat" "$cost_pat"
  fi
  if [[ -n $cost_pat ]]; then
    # Cost suites behind #if os(iOS) / canImport(UIKit) compile to nothing on macOS: skip when none are listed.
    if swift_list build/test/swift-cost-list.txt build/test/swift-cost-list.log \
        && cost_listed=$(python3 $results swift-listed build/test/swift-cost-list.txt "$cost_pat") \
        && (( cost_listed == 0 )); then
      :
    else
      run_swift_tests "swift test (cost suites)" swift-cost "$cost_pat" "" --no-parallel
    fi
  fi
fi

# run_tests <label> <xcresult> <log> <xcodebuild args...>: the run, a second try for the
# failures, and its summary lines. The xcodebuild args come last, without the result bundle.
# A package test process that died during the run: CRASH lines in the summary, the run failed,
# `crashed` set (scripts/lib/test_crashes.py; package runs only, where the test process is xctest).
# A check that fails fails the run too: it is never read as "no crash".
crash_check() {
  local label=$1 since=$2 log=$3 out rc=0
  [[ $label == "package tests"* ]] || return 0
  out=$(python3 $crashes report --since $since --root $ROOT --keep $ROOT/build/test --log $log --label "$label" --wait 20) || rc=$?
  case $rc in
    0) crashed=1; failed=1; print -r -- "$out" | tee -a $summary ;;
    1) ;;
    *) failed=1; note "FAIL $label: the crash check failed, so a dead test process cannot be ruled out ($log)" ;;
  esac
}

run_tests() {
  local label=$1 bundle=$2 log=$3; shift 3
  local rc=0 counts fails again out= crashed=0 began=$(date +%s)
  rm -rf $bundle ${bundle:r}-rerun.xcresult
  # First run only: a test that waits on SpringBoard every time still gets its whole second try.
  local watcher= watching=$log.watching
  rm -f "$log"
  if [[ $label == "UI "* ]]; then
    : >"$watching"
    system_stall_watch "$udid" "$log" "$label" "$watching" & watcher=$!
  fi
  xcb_idle_guard "$xcb_idle" "$log" "$@" -resultBundlePath "$bundle" || rc=$?
  [[ -z $watcher ]] || { rm -f "$watching"; wait $watcher || note "$label: the watch for a stuck SpringBoard failed"; }
  # A package test process that died is a CRASH, never a FLAKY test: xcodebuild restarts it and
  # the tests it took read as failures that may pass alone (2026-12-16: ShellUITests' death hid
  # behind eight test names). Named with its report's signature; the .ips is kept in build/test;
  # the tests it took are named below, with no second try.
  crash_check "$label" $began $log
  if (( rc == 124 )); then
    failed=1
    note "FAIL $label: xcodebuild wrote nothing for $xcb_idle s and was stopped ($log)"
    return
  fi
  if [[ ! -d $bundle ]]; then
    failed=1
    note "FAIL $label: no results, the build or the runner failed ($log)"
    grep -E 'error:|failed' $log | sort -u | head -15 || true
    return
  fi
  read p f s secs <<<"$(python3 $results xcresult-count $bundle)"
  # A run that asked for tests and ran none passes nothing: an id or a plan that selects no test
  # ends cleanly with 0 tests.
  if (( p + f + s == 0 )); then
    failed=1
    note "FAIL $label: no test ran (the tests asked for were not found, or the runner stopped first) ($log)"
    return
  fi
  fails=()
  if (( rc )) && ! out=$(python3 $results xcresult-failed $bundle); then
    failed=1
    note "FAIL $label: the run failed and its results could not be read ($bundle)"
    return
  fi
  (( rc == 0 )) || fails=(${(f)out})
  # The tests the run should have reached, to name the ones it never did (a crash or a stopped
  # runner took them): by id, never by count (a test reported twice hid one never run). A run
  # that ended cleanly is checked too: fewer tests than asked is never a pass.
  local listargs=() filter_args=() missing=() a
  for a in "$@"; do
    [[ $a == test ]] && listargs+=test-without-building || listargs+=$a
    [[ $a == -only-testing:* ]] && filter_args+=(--only "${a#-only-testing:}")
    [[ $a == -skip-testing:* ]] && filter_args+=(--skip "${a#-skip-testing:}")
  done
  # xcodebuild will not write over an earlier run's list: it fails, and every run then looked
  # stopped early and lost its retry.
  rm -f ${bundle:r}-list.json
  local listed=0 try read_ok=0 list_rc hung=0
  # Twice before giving up: on a loaded host the list can fail once (or come back unreadable).
  # Each try has a time limit: the list once sat at 0 % CPU after "Resolved source packages" for
  # 8+ minutes on test Mac 2 (2026-12-17) and held the job after its tests had finished.
  for try in 1 2; do
    rm -f ${bundle:r}-list.json
    listed=0 list_rc=0
    with_timeout $list_timeout "${listargs[@]}" -enumerate-tests -test-enumeration-style flat \
        -test-enumeration-format json -test-enumeration-output-path ${bundle:r}-list.json \
        >> ${log:r}-list.log 2>&1 || list_rc=$?
    if (( list_rc == 0 )); then
      listed=$(jq '[.. | objects | select(has("enabledTests")) | .enabledTests[]] | length' ${bundle:r}-list.json 2>/dev/null || print 0)
    elif (( list_rc == 142 )); then
      hung=$(( hung + 1 ))
      print -r -- "test.sh: the test list gave no answer in ${list_timeout}s (try $try) and was stopped" >> ${log:r}-list.log
    fi
    if (( listed > 0 )) && out=$(python3 $results xcresult-missing "${filter_args[@]}" $bundle ${bundle:r}-list.json); then
      read_ok=1
      break
    fi
  done
  if (( ! read_ok )); then
    failed=1
    if (( hung )); then
      # The results the run already has, then why they are not a pass.
      note "FAIL $label: $p passed, $f failed, $s skipped, ${secs}s; the test list (xcodebuild -enumerate-tests) gave no answer in ${list_timeout}s ($hung of 2 tries) and was stopped, so it is not known that every test asked ran (${log:r}-list.log; $bundle)"
      (( rc == 0 )) || print -l -- ${fails/#/  } | tee -a $summary
    elif (( rc == 0 )); then
      note "FAIL $label: $p passed, but the run's test list could not be read, so it is not known that every test asked ran ($bundle)"
    else
      note "FAIL $label: $f failed, and the run's test list could not be read, so the tests it never reached cannot be named ($bundle)"
      print -l -- ${fails/#/  } | tee -a $summary
    fi
    return
  fi
  missing=(${(f)out})
  if (( rc == 0 && ! ${#missing} && ! crashed )); then
    if (( p == 0 )); then
      # Every test asked skipped itself (a test for another kind of screen): not a failure,
      # never a pass; named.
      note "SKIPPED $label: all $s tests skipped themselves, ${secs}s ($bundle)"
      { python3 $results xcresult-skipped $bundle || print "  (their names could not be read)"; } | sed 's/^/  /' | tee -a $summary
    else
      note "PASS $label: $p passed, $s skipped, ${secs}s ($bundle)"
    fi
    if (( s )); then note_key_skips $log $label; fi
    return
  fi
  if (( ! retry || crashed )); then
    failed=1
    if (( ${#fails} || ${#missing} )); then
      note "FAIL $label: $f failed${missing:+, ${#missing} not reached}, $p passed ($bundle)"
      print -l -- ${fails/#/  } ${missing/#/  } | tee -a $summary
    else
      note "FAIL $label: $p passed, but the run failed without a failed test (crash or timeout?) ($log)"
      grep -E 'error:|failed|encountered an error' $log | sort -u | head -15 || true
    fi
    return
  fi
  if (( ! ${#fails} && ! ${#missing} )); then
    failed=1
    note "FAIL $label: $p passed, but the run failed without a failed test (crash or timeout?) ($log)"
    grep -E 'error:|failed|encountered an error' $log | sort -u | head -15 || true
    return
  fi
  # Named under the run's result line below; here only in the log.
  (( ${#missing} )) && print -r -- "$label: ${#missing} of $listed tests not reached; they go to the second try"
  # Only the failures, once. The -only-testing args go and these ids choose instead;
  # -skip-testing stays so a retried whole bundle still skips what the first run skipped.
  local args=()
  for a in "$@"; do [[ $a == -only-testing:* ]] || args+=$a; done
  args=(${args:/test/test-without-building})
  local rerun_rc=0
  # One id per test: a failure and a not-reached entry can name the same test in its two spellings.
  local asked=() seen=() id k
  for id in $fails $missing; do
    k=${id%\(\)}
    (( ${seen[(Ie)$k]} )) && continue
    seen+=$k; asked+=$id
  done
  # Each id is an argument: far more than the plans hold would pass the system's limit, and the
  # retry would never start. Past that, the run fails and names them.
  if (( ${#asked} > 3000 )); then
    failed=1
    note "FAIL $label: $f failed${missing:+, ${#missing} not reached}: too many to try again by id (${#asked}) ($bundle)"
    print -l -- ${asked/#/  } | tee -a $summary
    return
  fi
  local rerun_began=$(date +%s)
  xcb_idle_guard "$xcb_idle" "${log:r}-rerun.log" \
    "${args[@]}" ${^asked/#/-only-testing:} -resultBundlePath "${bundle:r}-rerun.xcresult" || rerun_rc=$?
  local stalls stalled
  read -r stalls stalled <<<"$(system_stalls "${log:r}-rerun.log")"
  (( ! stalls )) || note "SPRINGBOARD STUCK $label (second try): $stalls waits of 60 s on the simulator's SpringBoard, not on Plain, the last in $stalled"
  # A death on the second try is a CRASH too: never FLAKY.
  crash_check "$label (second try)" $rerun_began ${log:r}-rerun.log
  if (( rerun_rc == 124 )); then
    failed=1
    note "FAIL $label: the retry's xcodebuild wrote nothing for $xcb_idle s and was stopped (${log:r}-rerun.log)"
    print -l -- ${asked/#/  } | tee -a $summary
    return
  fi
  # Every asked test, as it ended on the second try: failed again, skipped, or not run at all (a
  # retry by id that selects nothing ends cleanly with 0 tests, 2026-12-11).
  local unpassed=() notrun=()
  if [[ -d ${bundle:r}-rerun.xcresult ]] && out=$(python3 $results xcresult-unpassed ${bundle:r}-rerun.xcresult $asked); then
    unpassed=(${(f)out})
  else
    # No results, or results that cannot be read: nothing asked is known to have passed.
    unpassed=(${^asked}' not run')
  fi
  notrun=(${(M)unpassed:#* not run})
  # A test the first run never reached that skipped itself on the second try ran: not a failure.
  # A test that failed and then skipped stays a failure.
  local kept=() line retryskips=()
  for line in $unpassed; do
    if [[ $line == *' skipped' ]] && (( ! ${fails[(Ie)${line% skipped}]} )); then
      retryskips+=${line% skipped}
      continue
    fi
    kept+=$line
  done
  unpassed=($kept)
  local first="$f failed${missing:+, ${#missing} not reached}"
  # FLAKY only when the second run ended cleanly and passed every asked test.
  if (( rerun_rc || ${#unpassed} || crashed )); then
    failed=1
    note "FAIL $label: $first; on a second try ${#unpassed} did not pass, ${#notrun} of them not run ($bundle)"
    print -l -- ${${unpassed:-$asked}/#/  } | tee -a $summary
  else
    local rp=0
    read rp _ _ _ <<<"$(python3 $results xcresult-count ${bundle:r}-rerun.xcresult 2>/dev/null || print 0)"
    if (( ! ${#fails} && p == 0 && ${rp:-0} == 0 )); then  # (skips only, on both tries)
      # Nothing failed and nothing passed on either try: every test skipped itself, a whole
      # bundle the first run never reached included.
      note "SKIPPED $label: all tests skipped themselves, a second try included ($bundle)"
      { python3 $results xcresult-skipped $bundle; python3 $results xcresult-skipped ${bundle:r}-rerun.xcresult; } 2>/dev/null | sed 's/^/  /' | tee -a $summary || true
    else
      # The tests that passed alone are the flaky ones; those that skipped themselves are named apart.
      local passedalone=(${asked:|retryskips})
      if (( ${#passedalone} )); then
        note "FLAKY $label: $first, then passed alone${retryskips:+ (${#retryskips} skipped themselves)} ($bundle)"
        print -l -- ${passedalone/#/  } ${retryskips/#/  skipped: } | tee -a $summary
        print -l -- $passedalone | sed "s/^/$plan /" >> build/test/flaky.txt
      else
        # Nothing failed; the tests the first run never reached ran on the second try and
        # skipped themselves.
        note "PASS $label: $p passed; ${#retryskips} not reached at first, then skipped themselves ($bundle)"
        print -l -- ${retryskips/#/  skipped: } | tee -a $summary
      fi
    fi
  fi
}

# PLAIN_TEST_ALLOWANCE: seconds a test may take, for a slower Mac (GitHub's, .github/workflows/ci.yml).
timeouts=(-test-timeouts-enabled YES -default-test-execution-time-allowance ${PLAIN_TEST_ALLOWANCE:-120} -maximum-test-execution-time-allowance 300)
# Idle guard for xcodebuild: must stay above the 300 s maximum test allowance.
xcb_idle=${PLAIN_XCODEBUILD_IDLE:-600}
if [[ ! $xcb_idle =~ '^[1-9][0-9]*$' ]] || (( xcb_idle <= 300 )); then
  print -u2 "test.sh: PLAIN_XCODEBUILD_IDLE must be an integer greater than 300 (got $xcb_idle)"
  exit 2
fi
# Time limit for each try of the test list that follows a run (xcodebuild -enumerate-tests).
list_timeout=${PLAIN_TEST_LIST_TIMEOUT:-240}
if [[ ! $list_timeout =~ '^[1-9][0-9]*$' ]]; then
  print -u2 "test.sh: PLAIN_TEST_LIST_TIMEOUT must be a positive integer (got $list_timeout)"
  exit 2
fi

# --- PlainKit on an iOS simulator ---
if [[ $pkg_ios != none ]]; then
  sim_for ${devices[1]} || exit 1
  pkg_main_only=() pkg_main_skip=() pkg_cost_only=()
  run_pkg_main=0
  if [[ $pkg_ios == all ]]; then
    run_pkg_main=1
    for s in $all_cost_suites; do
      pkg_main_skip+=("-skip-testing:$s")
      pkg_cost_only+=("-only-testing:$s")
    done
  else
    pkg_items=(${(s:,:)pkg_ios})
    # Whole targets first so an explicit id inside an already-selected target/cost suite is not duplicated.
    for item in $pkg_items; do
      [[ $item == */* ]] && continue
      run_pkg_main=1
      key="-only-testing:$item"
      (( ${pkg_main_only[(Ie)$key]} )) || pkg_main_only+=("$key")
      for s in $all_cost_suites; do
        if [[ ${s%%/*} == $item ]]; then
          skip_key="-skip-testing:$s"
          only_key="-only-testing:$s"
          (( ${pkg_main_skip[(Ie)$skip_key]} )) || pkg_main_skip+=("$skip_key")
          (( ${pkg_cost_only[(Ie)$only_key]} )) || pkg_cost_only+=("$only_key")
        fi
      done
    done
    for item in $pkg_items; do
      [[ $item == */* ]] || continue
      t=${item%%/*}
      rest=${item#*/}
      suite_id="$t/${rest%%/*}"
      if (( ${all_cost_suites[(Ie)$suite_id]} )); then
        suite_key="-only-testing:$suite_id"
        item_key="-only-testing:$item"
        (( ${pkg_cost_only[(Ie)$suite_key]} || ${pkg_cost_only[(Ie)$item_key]} )) \
          || pkg_cost_only+=("$item_key")
      else
        run_pkg_main=1
        target_key="-only-testing:$t"
        item_key="-only-testing:$item"
        (( ${pkg_main_only[(Ie)$target_key]} || ${pkg_main_only[(Ie)$item_key]} )) \
          || pkg_main_only+=("$item_key")
      fi
    done
  fi
  # The package builds into its own derived data: its scheme is not the app's.
  pkg_cmd=(zsh -c 'cd Packages/PlainKit && exec xcodebuild "$@"' xcodebuild
    -scheme PlainKit-Package -destination "id=$udid" -derivedDataPath $ROOT/build/pkg${PLAIN_SANITIZER:+-$PLAIN_SANITIZER} $timeouts
    ${PLAIN_SANITIZER:+-enable${(C)PLAIN_SANITIZER}Sanitizer} ${PLAIN_SANITIZER:+YES} test)
  if (( run_pkg_main )); then
    pkg_main_label=${(j:,:)${(@)pkg_main_only#-only-testing:}}
    run_tests "package tests on $simname${pkg_main_label:+ ($pkg_main_label)}" \
      $ROOT/build/test/package-ios.xcresult $ROOT/build/test/package-ios.log \
      "${pkg_cmd[@]}" "${pkg_main_only[@]}" "${pkg_main_skip[@]}"
  fi
  if (( ${#pkg_cost_only} )); then
    run_tests "package tests on $simname (cost suites)" \
      $ROOT/build/test/package-ios-cost.xcresult $ROOT/build/test/package-ios-cost.log \
      "${pkg_cmd[@]}" -parallel-testing-enabled NO "${pkg_cost_only[@]}"
  fi
fi

# --- UI tests ---
if (( ui )); then
  scripts/build.sh
  wide=${TEST_RUNNER_PLAIN_WIDE-}
  for d in $devices; do
    sim_for $d || exit 1
    # The Duo is closed here and nothing in this run opens it, but it has two screens: the tests can't
    # tell. The Wide tests skip before their launch. A value given from outside stands.
    if [[ $d == duo ]]; then export TEST_RUNNER_PLAIN_WIDE=${wide:-0}
    elif [[ -n $wide ]]; then export TEST_RUNNER_PLAIN_WIDE=$wide
    else unset TEST_RUNNER_PLAIN_WIDE; fi
    run_tests "UI $plan on $simname${only:+ (${#only} ids)}" \
      build/test/$plan-$d.xcresult build/test/$plan-$d.log \
      xcodebuild -project Plain.xcodeproj -scheme Plain -testPlan $plan -destination "id=$udid" \
      -derivedDataPath build/sim $timeouts test-without-building $only $skip
    # One booted simulator at a time: the machine is shared.
    _sim_set_shutdown "$udid" || {
      note "FAIL shutdown $simname ($udid)"
      print -u2 "test.sh: failed to shut down $simname ($udid)"
      exit 1
    }
  done
fi
exit $failed
