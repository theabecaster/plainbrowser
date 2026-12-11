#!/bin/zsh
# The one command for testing a change (docs/testing.md). It picks the tests your change needs
# and runs them on a test Mac through the shared job queue, in one job.
#
#   scripts/check.sh              tier 1, every fix round: the package test targets and UI tests
#                                 the change touches (git diff dev...HEAD plus uncommitted files)
#   scripts/check.sh --merge      tier 2, before merging into dev: all package tests (macOS and an
#                                 iOS simulator), the Check plan on the iPhone 17 and iPhone Duo,
#                                 and the Wide tests the change touches on an iPad
#   scripts/check.sh --all        tier 3, nightly and before TestFlight: everything, slow tests too
#
#   --wide          tier 1 also runs the Wide tests the change touches (iPad simulator)
#   --dry-run       print what would run, and why; run nothing
#   --host <name>   the test Mac: an alias from PLAIN_BUILD_HOSTS in scripts/local.env (mac1, mac2)
#                   or its ssh name; default PLAIN_TEST_HOST, else the first test Mac
#   --base <ref>    compare with this instead of dev
#   --lint          check PlainUITests/features.json, the Check and Wide plans, quarantine.txt and
#                   the fixed sleeps in tests (scripts/lib/test-sleeps.txt), and run the job
#                   queue's own tests (scripts/lib/plain-remote-test.zsh: fake hosts, about 2 minutes)
#   --status [rev]  whether rev (default HEAD) has a green tier-2 result; scripts/testflight.sh asks
#
# The lane (the job's folder on the test Mac) is PLAIN_LANE or this checkout's folder name. Its
# simulators are plain-<lane>-*, made and deleted by scripts/test.sh. Results come back to
# build/check/<time>/ (summary.txt, logs, and the result bundles when something failed); flaky
# tests are added to build/flaky.log. Each tier-2 or tier-3 result of a committed, clean tree is
# recorded in the repository's shared git folder (plain-check.log) for --status.
# Exit status: 0 when every test passed (FLAKY counts as passed, and is reported).
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/remote.zsh"

tier=1 wide=0 dry=0 base="" lint=0 want_status=0 status_rev=HEAD
host=${PLAIN_TEST_HOST:-}
while (( $# )); do
  case $1 in
    --merge) tier=2 ;;
    --all) tier=3 ;;
    --wide) wide=1 ;;
    --dry-run) dry=1 ;;
    --host) host=$2; shift ;;
    --base) base=$2; shift ;;
    --lint) lint=1 ;;
    --status) want_status=1; [[ ${2:-} != -* && -n ${2:-} ]] && { status_rev=$2; shift; } ;;
    -h|--help) sed -n '2,25p' $0; exit 0 ;;
    *) print -u2 "check.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done

log_file=$(git rev-parse --git-common-dir)/plain-check.log
log_file=${log_file:A}

# --status: a warning, never a failure. Green = a passing tier-2/3 check.sh run of the same tree,
# or the CI run on the push to dev for this commit (docs/testing.md, "Where results go").
if (( want_status )); then
  sha=$(git rev-parse --verify "$status_rev^{commit}") tree=$(git rev-parse "$status_rev^{tree}")
  if [[ -f $log_file ]] && awk -v t=$tree '$3 >= 2 && $4 == t && ($6 == "pass" || $6 == "flaky") { found = 1 } END { exit !found }' $log_file; then
    print "check: tier 2 passed for ${sha:0:10} (scripts/check.sh, $(awk -v t=$tree '$4 == t { d = $1 } END { print d }' $log_file))"
    exit 0
  fi
  runs=$(gh run list --workflow ci.yml --commit $sha --event push --json conclusion,url,status -q '.[] | "\(.status) \(.conclusion) \(.url)"' 2>/dev/null || true)
  if [[ $runs == *"completed success "* ]]; then
    print "check: CI on dev passed for ${sha:0:10}"
    exit 0
  fi
  print -u2 "warning: no green tier-2 result for ${sha:0:10}."
  if [[ -n $runs ]]; then
    print -u2 "  CI on dev for this commit: ${runs//$'\n'/; }"
    print -u2 "  A hosted failure is a filter, not a verdict: rerun what it lists on a test Mac."
  fi
  print -u2 "  Run scripts/check.sh --merge on this commit (docs/testing.md)."
  exit 0
fi

if ! python3 scripts/lib/check_select.py --lint; then
  print -u2 "check.sh: fix PlainUITests/features.json, the plans or quarantine.txt first (docs/testing.md)"
  exit 2
fi
# Fixed sleeps in tests only go down: a sleep before a check fails on a loaded test Mac.
python3 scripts/lib/test_sleeps.py || exit 2
# Frameworks the app loads on first use, never at launch: an import in any app source links the
# framework, and dyld then loads it before main on every launch (docs/decisions.md, "PassKit
# loads on the first pass": 50 to 70 ms and 4 MB). They are called by name (`WalletPassKit`,
# `CalendarKit`, `ContactsKit`).
lazy_frameworks=(PassKit EventKit EventKitUI Contacts ContactsUI)
lazy_dirs=($ROOT/Packages/PlainKit/Sources $ROOT/Plain $ROOT/PlainShare $ROOT/PlainWidgets $ROOT/PlainNotifications)
for framework in $lazy_frameworks; do
  # Any form: `@preconcurrency import X`, `public import X`, `import class X.Y`.
  found=0
  grep -rnE --include='*.swift' \
    "^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+((class|struct|enum|protocol|typealias|func|var|let)[[:space:]]+)?$framework([.[:space:]]|\$)" \
    $lazy_dirs >&2 || found=$?
  if (( found == 0 )); then
    print -u2 "check.sh: $framework must not be imported in app code: it would load at every launch (docs/decisions.md, \"PassKit loads on the first pass\")"
    exit 2
  elif (( found != 1 )); then
    print -u2 "check.sh: could not search the app's sources for imports of $framework (grep exit $found)"
    exit 2
  fi
done
if (( lint )); then
  # The job queue's tests: fake hosts in a temp folder, no test Mac and no real slot.
  zsh scripts/lib/plain-remote-test.zsh || { print -u2 "check.sh: the job queue's tests failed (scripts/lib/plain-remote-test.zsh)"; exit 2; }
  print "check lint: ok"; exit 0
fi

# host: the test Mac's alias, for what this prints and the queue; ssh_host: what rsync gets.
if [[ -z $host ]]; then hosts=$(build_hosts) || exit 2; host=${${(f)hosts}[1]%% *}; fi
resolved=$(build_host $host) || { print -u2 "check.sh: --host is a test Mac (never this Mac)"; exit 2; }
host=${resolved%% *} ssh_host=${resolved#* }
lane=${PLAIN_LANE:-${ROOT:t}}
[[ $lane =~ '^[A-Za-z0-9._-]+$' ]] || { print -u2 "check.sh: PLAIN_LANE must be letters, digits, . _ -"; exit 2; }

sel_args=(--tier $tier)
[[ -n $base ]] && sel_args+=(--base $base)
(( wide )) && sel_args+=(--wide)
plan=$(python3 scripts/lib/check_select.py $sel_args)

flag=("" " (--merge)" " (--all)")
print "check: tier $tier${flag[$tier]}, $(jq '.files | length' <<<$plan) changed files"
jq -r '.what[] | "  " + .' <<<$plan
if (( tier == 2 )); then
  if [[ $(jq -r .perfAB <<<$plan) == true ]]; then
    print "  perf A/B needed: app sources changed (scripts/perf-ab.sh perf-baseline; it runs alongside, never holds a release; docs/testing.md)"
  else
    print "  perf A/B not needed: no app source changed"
  fi
fi
q=$(jq -r '.quarantined | length' <<<$plan)
(( q )) && print "  skipped, quarantined: $(jq -r '.quarantined | join(" ")' <<<$plan)"

# The job: one queued command, every test.sh run in it, whatever fails.
# First line: the tree the lane holds (plain-remote snapshots what it copied), so the result is
# recorded only for exactly that content.
# Each job keeps its failing runs' evidence in a folder of its own (scripts/test.sh keep_failed), so
# bringing it back never takes another job's.
keep_id=$(date +%Y%m%d-%H%M%S)-$$
cmd="print -r -- \"plain-check tree \$(git rev-parse 'HEAD^{tree}' 2>/dev/null)\"; rm -rf build/test && mkdir -p build/test && export PLAIN_KEEP_DIR=build/test-kept/$keep_id && rc=0"
for r in ${(f)"$(jq -c '.runs[]' <<<$plan)"}; do
  args=(${(qq)${(f)"$(jq -r '.[]' <<<$r)"}})
  cmd+="; PLAIN_SIM_PREFIX=plain-$lane scripts/test.sh ${(j: :)args} || rc=1"
done
# The job's last step marks its evidence folder complete: only then is it removed on the host.
# Markers older than 24 h (their check.sh died before fetching) go here too, failure or not.
cmd+="; mkdir -p build/test-kept && { find build/test-kept -maxdepth 1 -name '*.complete' -mmin +1440 -delete 2>/dev/null || true; } && touch build/test-kept/$keep_id.complete"
cmd+='; exit $rc'
# The job's kind for the queue: build when no run starts a simulator (macOS package tests only),
# so it may take a test Mac's build-only slot (PLAIN_SIM_SLOTS; docs/testing.md).
jobkind=build
for r in ${(f)"$(jq -c '.runs[]' <<<$plan)"}; do
  jq -e 'index("--no-ui") != null and index("--package-ios") == null' <<<$r >/dev/null || jobkind=sim
done

if (( dry )); then
  print "why:"
  jq -r '.reasons[] | "  " + .' <<<$plan
  print "job on $host, lane $lane, kind ${PLAIN_REMOTE_KIND:-$jobkind}:"
  print -r -- "  $cmd"
  exit 0
fi
if [[ $(jq '.runs | length' <<<$plan) == 0 ]]; then
  print "check: nothing to test for this change"
  exit 0
fi
(( tier == 3 )) && print "check: tier 3 takes hours; it holds one job slot on $host until it ends"

# The installed queue, ~/.claude/scripts/plain-remote.zsh (a copy of scripts/lib/plain-remote.zsh),
# the one every lane runs whatever its checkout holds, so a new queue holds for every lane as soon
# as it is installed; the repo copy only where none is installed.
queue=(zsh $HOME/.claude/scripts/plain-remote.zsh)
[[ -f $queue[2] ]] || queue=(zsh $ROOT/scripts/lib/plain-remote.zsh)
start=$SECONDS
rc=0
joblog=$(mktemp -t plain-check)
trap 'rm -f $joblog' EXIT
# The queue's status, not tee's (and not that of a `|| true`, which would reset pipestatus).
PLAIN_REMOTE_KIND=${PLAIN_REMOTE_KIND:-$jobkind} $queue $host $lane "$cmd" 2>&1 | tee $joblog && rc=0 || rc=${pipestatus[1]}
lane_tree=$(sed -n 's/^plain-check tree //p' $joblog | head -1)
took=$(( SECONDS - start ))

out=build/check/$(date +%Y%m%d-%H%M%S)
mkdir -p $out
excl=(--exclude '*.xcresult')
(( rc )) && excl=()
rsync -az --timeout=600 $excl "$ssh_host:plain-lanes/$lane/build/test/" "$out/" 2>/dev/null \
  || print -u2 "check.sh: could not copy the results from $host:plain-lanes/$lane/build/test"
# This job's kept evidence of failing and FLAKY runs (scripts/test.sh keep_failed): brought back,
# then removed there only once the copy is whole. Best effort: never changes the verdict.
# Removed there only when the job had marked it complete BEFORE the copy started (a job the queue
# lost track of may still be adding to it) and the copy is whole; any doubt (an ssh error, no
# marker) leaves it on the host and says so. ssh: 0 = there, 1 = not there, other = unknown.
kept_dir=plain-lanes/$lane/build/test-kept/$keep_id
# Every call here is bounded by the clock (a stalled connection or a stuck remote command ends after
# 120 s, perl's alarm as in lib/plain-remote.zsh); on a timeout the evidence stays there.
kssh=(perl -e 'alarm shift; exec @ARGV' 120 ssh -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$ssh_host")
done_rc=0; $kssh "test -e $kept_dir.complete" 2>/dev/null || done_rc=$?
dir_rc=0; $kssh "test -d $kept_dir" 2>/dev/null || dir_rc=$?
if (( dir_rc == 0 )); then
  # --timeout: a stalled copy ends (and keeps the evidence there) long before keep_failed's 24 h reaper.
  if rsync -az --timeout=600 "$ssh_host:$kept_dir/" "$out/kept/" 2>/dev/null; then
    print "check.sh: failure evidence in $out/kept/"
    if (( done_rc == 0 )); then
      $kssh "rm -rf $kept_dir $kept_dir.complete" 2>/dev/null \
        || print -u2 "check.sh: could not remove the copied evidence on $host ($kept_dir)"
    else
      print -u2 "check.sh: the job had not marked its evidence complete; also left on $host in $kept_dir"
    fi
  else
    print -u2 "check.sh: could not bring back the failure evidence; it stays on $host in $kept_dir"
  fi
elif (( dir_rc == 1 && done_rc == 0 )); then
  $kssh "rm -f $kept_dir.complete" 2>/dev/null || true
elif (( dir_rc != 1 || (done_rc != 0 && done_rc != 1) )); then
  print -u2 "check.sh: could not check $host for failure evidence (ssh failed); look in $kept_dir"
fi
ln -sfn ${out:t} build/check/latest
if [[ -s $out/flaky.txt ]]; then
  sed "s/^/$(date +%Y-%m-%dT%H:%M) $lane $(git rev-parse --short HEAD) /" $out/flaky.txt >> build/flaky.log
fi

result=pass
(( rc )) && result=fail
[[ $result == pass && -s $out/flaky.txt ]] && result=flaky
# Recorded for --status only for the content that really ran: the lane's tree, when it is a
# commit's tree here (HEAD's, or an earlier one if HEAD moved during the run).
if (( tier >= 2 )) && [[ -n $lane_tree ]]; then
  # awk reads to the end: an early exit would SIGPIPE git log, and pipefail with set -e would end
  # the script (exit 141) before it records the result.
  sha=$(git log -n 200 --format='%H %T' HEAD | awk -v t=$lane_tree '$2 == t && !found { print $1; found = 1 }')
  if [[ -n $sha ]]; then
    print -r -- "$(date +%Y-%m-%dT%H:%M) $lane $tier $lane_tree $sha $result" >> $log_file
  else
    print "  not recorded for --status: the tested files were not a commit (uncommitted changes)"
  fi
fi

print
[[ -f $out/summary.txt ]] && grep -E '^(FAIL|FLAKY)|^  ' $out/summary.txt || true
print "check: ${(U)result} (tier $tier) in $(( took / 60 ))m $(( took % 60 ))s on $host"
print "  results: $out (summary.txt, logs$( (( rc )) && print ", result bundles"))"
(( rc )) || print "  result bundles: on $host, ~/plain-lanes/$lane/build/test/"
[[ $result == flaky ]] && print "  flaky tests are logged in build/flaky.log; one that flakes twice in a week goes in PlainUITests/quarantine.txt"
exit $rc
