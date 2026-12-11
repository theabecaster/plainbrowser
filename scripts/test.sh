#!/bin/zsh
# Runs Plain's tests on the Mac it runs on. Agents don't call it directly: scripts/check.sh picks
# the tests for a change and runs this on a test Mac through the job queue (docs/testing.md).
#
#   scripts/test.sh [--swift all|none|<Target,...>] [--package-ios all|none|<Target,...>]
#                   [--plan <name>] [--only <id>]... [--skip <id>]... [--devices duo,17,ipad]
#                   [--no-ui] [--no-retry] [--slow] [--built] [--allowance <s>]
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
#   --built         the app is already built for testing in build/sim (scripts/build.sh): the
#                   UI run does not build it again (the CI workflow builds in a step of its own).
#   --allowance     XCTest's execution time allowance per test, in seconds (default 120; the
#                   maximum is 2.5 times it). The hosted CI runners (3 cores) use 300.
#   PLAIN_BUILD_SETTINGS (environment): extra build settings for the package build, as for
#                   scripts/build.sh.
#
# With no options it does what it always did: all of `swift test`, then the Smoke plan on the
# iPhone Duo and iPhone 17 simulators.
# Simulators are <prefix>-<device>, prefix PLAIN_SIM_PREFIX (default plain-<lane>: PLAIN_LANE or this
# checkout's folder name, so two lanes on one Mac never share a simulator), cloned from the Mac's
# templates (scripts/lib/sim.zsh) and deleted afterwards unless KEEP_SIMS=1. Only simulators named
# plain-* are ever touched. Each test is capped by XCTest's execution time allowance.
# Failed tests run once more, alone. A test that passes the second time is FLAKY: it is reported
# and logged (build/test/flaky.txt), never silently green. One that fails twice is a failure.
# Output: a line per step in build/test/summary.txt (also printed); logs and result bundles in
# build/test/. Exit status 0 only when nothing failed.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"

swift=all pkg_ios=none plan=Smoke ui=1 retry=1 slow=0 built=0 allowance=120
only=() skip=() devices=(duo 17)
while (( $# )); do
  case $1 in
    --swift) swift=$2; shift ;;
    --package-ios) pkg_ios=$2; shift ;;
    --plan) plan=$2; shift ;;
    --only) only+=("-only-testing:$2"); shift ;;
    --skip) skip+=("-skip-testing:$2"); shift ;;
    --devices) devices=(${(s:,:)2}); shift ;;
    --no-ui) ui=0 ;;
    --no-retry) retry=0 ;;
    --slow) slow=1 ;;
    --built) built=1 ;;
    --allowance) allowance=$2; shift ;;
    -h|--help) sed -n '2,38p' $0; exit 0 ;;
    *) print -u2 "test.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done
[[ $allowance == <1-> ]] || { print -u2 "test.sh: --allowance is whole seconds"; exit 2; }
[[ -f PlainUITests/$plan.xctestplan ]] || { print -u2 "test.sh: no plan PlainUITests/$plan.xctestplan"; exit 2; }
(( slow )) && export PLAIN_SLOW_TESTS=1 TEST_RUNNER_PLAIN_SLOW_TESTS=1
# Swift Testing starts every test of a target at once by default (no width limit). On the
# simulator that put about 21 WebEngine tests, each with its own web views and server, on the CPU
# together: a localhost page took 0.8 s at the median and up to 18 s, and waits timed out under
# load (lane flaky-tests, 2026-12-08). At most one test case per core runs at a time, and at most
# 8 (WebEngineTests at 8: 121 s instead of 233 s, slowest page load 2.5-3.9 s instead of 10-18 s).
cores=$(sysctl -n hw.ncpu)
export TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${PLAIN_TEST_WIDTH:-$(( cores < 8 ? cores : 8 ))}

PREFIX=${PLAIN_SIM_PREFIX:-plain-${${PLAIN_LANE:-${ROOT:t}}//[^A-Za-z0-9._-]/-}}
[[ $PREFIX == plain || $PREFIX == plain-* ]] || { print -u2 "PLAIN_SIM_PREFIX must start with plain"; exit 1; }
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

created=()
cleanup() {
  [[ "${KEEP_SIMS:-0}" == 1 ]] && return
  for name in $created; do
    local udid=$(sim_udid $name)
    [[ -n "$udid" ]] && { xcrun simctl shutdown "$udid" 2>/dev/null || true; xcrun simctl delete "$udid" 2>/dev/null || true; }
  done
}
trap cleanup EXIT

# Sets udid to <prefix>-<device>'s, made when missing (not in a subshell: `created` must keep it).
sim_for() {
  local name=$PREFIX-$1
  udid=$(sim_udid $name)
  if [[ -z $udid ]]; then
    udid=$(sim_new $name ${=TYPES[$1]})
    created+=$name
  fi
}

# Every UI test launch must use throwaway state, wherever it runs. Refuse otherwise.
scripts/lib/check-isolation.zsh

# True when the swift test run ended every test its filter selects (none were cut off by a
# crash): a second try of the failures alone is fair only then. Prints the counts. A failed test
# never stops the run: SwiftPM runs each target's bundle to its end, then the next. Swift
# Testing's cases come from its xUnit file, XCTest's from the log (SwiftPM 6.4 writes no XCTest
# xUnit file); counting both against the whole list read every failure as a stopped run, so no
# failure ever got its second try (lane flaky-load, 2026-12-09).
swift_complete() {
  # The list can fail on a loaded Mac (batch of 2026-12-09: an empty list): once more, and its
  # errors kept in swift-list.log.
  local try
  for try in 1 2; do
    (cd Packages/PlainKit && swift test list --skip-build 2>>$ROOT/build/test/swift-list.log) > build/test/swift-list.txt \
      && [[ -s build/test/swift-list.txt ]] && break
    (( try == 2 )) && return 1
  done
  python3 $results swift-complete build/test/swift-list.txt "${filter[2]:-.}" build/test/swift.log build/test/swift*.xml(N)
}

# keep_failed <bundle or log...>: a run that failed or was FLAKY keeps its evidence (result bundles
# with their screenshots and recording, and logs) in <root>/<time>-<pid>-<name>/, outside
# build/test, which the next run here and every check.sh clear: a loop of repeats keeps each
# failure's evidence (a DarkPages bar-swipe failure, 1 of 15, lost its screenshots that way,
# 2026-12-11). <root> is PLAIN_KEEP_DIR (check.sh gives each job its own, and brings it back), else
# build/test-kept/loose. A capture is copied into a .part folder and named only once every copy
# worked, so a failed one never counts; a .part left by an interrupted copy is removed after 1 h.
# The newest PLAIN_KEEP_FAILED (default 5) in <root> are kept (bundles are large), and any other
# job's folder older than 24 h is removed: its check.sh died before bringing it back (a queued job
# ends within 6 h, so none older is still running or being fetched), with any leftover .complete
# marker (check.sh). Best effort: nothing here can
# change a verdict or stop the script.
keep_failed() {
  setopt localoptions extendedglob
  local n=${PLAIN_KEEP_FAILED:-5} root=${PLAIN_KEEP_DIR:-build/test-kept/loose} src stamp dest ok=1
  [[ $n == <-> ]] || n=5
  stamp=$(date +%Y%m%d-%H%M%S 2>/dev/null) || stamp=nodate
  dest=$root/$stamp-$$-${1:t:r}
  { rm -rf $dest.part; mkdir -p $dest.part; } 2>/dev/null || { print -r -- "  could not keep the evidence ($dest)"; return 0; }
  for src in "$@"; do
    if [[ -e $src ]]; then
      { cp -R $src $dest.part/; } 2>/dev/null || ok=0
    fi
  done
  if (( ok )) && { mv $dest.part $dest; } 2>/dev/null; then
    print -r -- "  kept for evidence: $dest"
  else
    { rm -rf $dest.part; } 2>/dev/null || true
    print -r -- "  could not keep the evidence of ${1:t} (a copy failed)"
  fi
  local kept=($root/*~*.part(N/On)) stale=($root/*.part(N/ms+3600))
  if (( ${#kept} > n )); then
    { rm -rf ${kept[$((n + 1)),-1]}; } 2>/dev/null || true
  fi
  (( ${#stale} )) && { rm -rf $stale; } 2>/dev/null || true
  { find build/test-kept -mindepth 1 -maxdepth 1 -mmin +1440 ! -path "$root" ! -path "$root.complete" -exec rm -rf {} + ; } 2>/dev/null || true
  return 0
}

# --- swift test (macOS) ---
if [[ $swift != none ]]; then
  filter=()
  [[ $swift != all ]] && filter=(--filter "^(${(j:|:)${(s:,:)swift}})\\.")
  rm -f build/test/swift*.xml(N) build/test/swift-list.log
  label="swift test${filter:+ ($swift)}"
  if (cd Packages/PlainKit && swift test $filter --xunit-output $ROOT/build/test/swift.xml) > build/test/swift.log 2>&1; then
    read run bad <<<"$(python3 $results swift-count build/test/swift.log build/test/swift*.xml(N))"
    note "PASS $label: $run tests"
  else
    fails=(${(f)"$(python3 $results swift-failed build/test/swift.log build/test/swift*.xml(N))"})
    if (( ! ${#fails} )); then
      failed=1
      note "FAIL $label: no test failed, so the build or the runner did (build/test/swift.log)"
      grep -E 'error:' build/test/swift.log | sort -u | head -15 || true
    elif (( retry )) && python3 $results swift-crashed build/test/swift.log; then
      failed=1
      note "FAIL $label: ${#fails} failed, and a test process crashed (build/test/swift.log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    elif (( retry )) && ! counts=$(swift_complete); then
      failed=1
      note "FAIL $label: ${#fails} failed, and the run stopped before every test ran (${counts:-no list}; build/test/swift.log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    elif (( retry )); then
      rm -rf build/test/swift-rerun && mkdir -p build/test/swift-rerun
      rerun_rc=0
      # Each id whole: a Swift Testing id goes on with its source location ("/File.swift:12:6"),
      # so the pattern ends at a slash or the end, never at the end alone.
      (cd Packages/PlainKit && swift test --skip-build --filter "^(${(j:|:)fails})(/|\$)" \
        --xunit-output $ROOT/build/test/swift-rerun/swift.xml) > build/test/swift-rerun.log 2>&1 || rerun_rc=$?
      # FLAKY only when the second run ended cleanly and every failed test passed in it (not
      # skipped, not missing).
      print -rl -- $fails > build/test/swift-rerun/ids.txt
      again=(${(f)"$(python3 $results swift-unpassed build/test/swift-rerun/ids.txt build/test/swift-rerun.log build/test/swift-rerun/swift*.xml(N))"})
      if (( rerun_rc || ${#again} )); then
        failed=1
        note "FAIL $label: ${#fails} failed, ${#again} again on a second try (build/test/swift.log)"
        print -l -- ${${again:-$fails}/#/  } | sed 's/\\//g' | tee -a $summary
      else
        note "FLAKY $label: ${#fails} failed, then passed alone (build/test/swift.log)"
        print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
        print -l -- $fails | sed 's/\\//g; s/^/swift /' >> build/test/flaky.txt
      fi
    else
      failed=1
      note "FAIL $label: ${#fails} failed (build/test/swift.log)"
      print -l -- ${fails/#/  } | sed 's/\\//g' | tee -a $summary
    fi
    keep_failed build/test/swift.log build/test/swift*.xml(N) build/test/swift-list.*(N) build/test/swift-rerun.log build/test/swift-rerun
  fi
fi

# run_tests <label> <xcresult> <log> <xcodebuild args...>: the run, a second try for the
# failures, and its summary lines. The xcodebuild args come last, without the result bundle.
run_tests() {
  local label=$1 bundle=$2 log=$3; shift 3
  local rc=0 counts fails again
  rm -rf $bundle ${bundle:r}-rerun.xcresult
  "$@" -resultBundlePath $bundle > $log 2>&1 || rc=$?
  if [[ ! -d $bundle ]]; then
    failed=1
    note "FAIL $label: no results, the build or the runner failed ($log)"
    grep -E 'error:|failed' $log | sort -u | head -15 || true
    keep_failed $log
    return
  fi
  read p f s secs <<<"$(python3 $results xcresult-count $bundle)"
  if (( rc == 0 )); then
    note "PASS $label: $p passed, $s skipped, ${secs}s ($bundle)"
    return
  fi
  fails=(${(f)"$(python3 $results xcresult-failed $bundle)"})
  if (( ! ${#fails} )); then
    failed=1
    note "FAIL $label: $p passed, but the run failed without a failed test (crash or timeout?) ($log)"
    grep -E 'error:|failed|encountered an error' $log | sort -u | head -15 || true
    keep_failed $bundle $log
    return
  fi
  # A second try of the failures alone is fair only when the first run reached every test.
  local listargs=() expected=0 a
  for a in "$@"; do [[ $a == test ]] && listargs+=test-without-building || listargs+=$a; done
  # xcodebuild will not write over an earlier run's list: it fails, and every run then looked
  # stopped early ("N of 0 tests ran") and lost its retry.
  rm -f ${bundle:r}-list.json
  if "${listargs[@]}" -enumerate-tests -test-enumeration-style flat -test-enumeration-format json \
      -test-enumeration-output-path ${bundle:r}-list.json > ${log:r}-list.log 2>&1; then
    expected=$(jq '[.. | objects | select(has("enabledTests")) | .enabledTests[]] | length' ${bundle:r}-list.json 2>/dev/null || print 0)
  fi
  if (( retry && (expected == 0 || p + f + s < expected) )); then
    failed=1
    note "FAIL $label: $f failed, and $(( p + f + s )) of ${expected:-?} tests ran: the run stopped early ($bundle)"
    print -l -- ${fails/#/  } | tee -a $summary
    keep_failed $bundle $log ${log:r}-list.log ${bundle:r}-list.json
    return
  fi
  if (( ! retry )); then
    failed=1
    note "FAIL $label: $f failed, $p passed ($bundle)"
    print -l -- ${fails/#/  } | tee -a $summary
    keep_failed $bundle $log
    return
  fi
  # Only the failures, once. The args that chose tests go; these ids choose instead.
  local args=() a
  for a in "$@"; do [[ $a == -only-testing:* || $a == -skip-testing:* ]] || args+=$a; done
  args=(${args:/test/test-without-building})
  local rerun_rc=0
  "${args[@]}" ${^fails/#/-only-testing:} -resultBundlePath ${bundle:r}-rerun.xcresult > ${log:r}-rerun.log 2>&1 || rerun_rc=$?
  again=(); local rp=0
  if [[ -d ${bundle:r}-rerun.xcresult ]]; then
    again=(${(f)"$(python3 $results xcresult-failed ${bundle:r}-rerun.xcresult)"})
    read rp _ _ _ <<<"$(python3 $results xcresult-count ${bundle:r}-rerun.xcresult)"
  fi
  # FLAKY only when the second run ended cleanly and ran every failed test.
  if (( rerun_rc || ${#again} || ${rp:-0} < ${#fails} )); then
    failed=1
    note "FAIL $label: $f failed, ${#again} again on a second try ($bundle)"
    print -l -- ${${again:-$fails}/#/  } | tee -a $summary
    keep_failed $bundle ${bundle:r}-rerun.xcresult $log ${log:r}-rerun.log
  else
    note "FLAKY $label: $f failed, then passed alone ($bundle)"
    print -l -- ${fails/#/  } | tee -a $summary
    print -l -- $fails | sed "s/^/$plan /" >> build/test/flaky.txt
    keep_failed $bundle ${bundle:r}-rerun.xcresult $log ${log:r}-rerun.log
  fi
}

timeouts=(-test-timeouts-enabled YES -default-test-execution-time-allowance $allowance -maximum-test-execution-time-allowance $(( allowance * 5 / 2 )))

# --- PlainKit on an iOS simulator ---
if [[ $pkg_ios != none ]]; then
  sim_for ${devices[1]}
  targets=()
  [[ $pkg_ios != all ]] && targets=(${^${(s:,:)pkg_ios}/#/-only-testing:})
  # The package builds into its own derived data: its scheme is not the app's.
  run_tests "package tests on $PREFIX-${devices[1]}${targets:+ ($pkg_ios)}" \
    $ROOT/build/test/package-ios.xcresult $ROOT/build/test/package-ios.log \
    zsh -c 'cd Packages/PlainKit && exec xcodebuild "$@"' xcodebuild \
    -scheme PlainKit-Package -destination "id=$udid" -derivedDataPath $ROOT/build/pkg $timeouts ${=PLAIN_BUILD_SETTINGS:-} test $targets
fi

# --- UI tests ---
if (( ui )); then
  (( built )) || scripts/build.sh
  for d in $devices; do
    sim_for $d
    run_tests "UI $plan on $PREFIX-$d${only:+ (${#only} ids)}" \
      build/test/$plan-$d.xcresult build/test/$plan-$d.log \
      xcodebuild -project Plain.xcodeproj -scheme Plain -testPlan $plan -destination "id=$udid" \
      -derivedDataPath build/sim $timeouts test-without-building $only $skip
    # One booted simulator at a time: the machine is shared.
    xcrun simctl shutdown "$udid" 2>/dev/null || true
  done
fi
[[ $pkg_ios != none ]] && { xcrun simctl shutdown "$(sim_udid $PREFIX-${devices[1]})" 2>/dev/null || true; }
exit $failed
