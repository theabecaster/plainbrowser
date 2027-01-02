#!/bin/zsh
# The one command for testing a change (docs/testing.md). It picks the tests your change needs
# and runs them on a test Mac (or this Mac, with --host local) through the shared job queue, in one job.
#
#   scripts/check.sh              tier 1, every fix round: the package test targets and UI tests
#                                 the change touches (git diff dev...HEAD plus uncommitted files)
#   scripts/check.sh --merge      tier 2, before merging into dev: all package tests (macOS and an
#                                 iOS simulator), the Check plan on the iPhone 17 and iPhone Duo,
#                                 and the Wide tests the change touches on an iPad
#   scripts/check.sh --all        tier 3, nightly and before TestFlight: everything, slow tests too,
#                                 and the countdown model at its full cap as a second job: build
#                                 kind, on test Mac 2 (PLAIN_COUNTDOWN_HOST to change it)
#
#   --wide          tier 1 also runs the Wide tests the change touches (iPad simulator)
#   --dry-run       print what would run, and why; run nothing
#   --host <name>   a test Mac alias from PLAIN_BUILD_HOSTS (mac1, mac2), its ssh name, or local
#                   (this Mac, through the queue); default PLAIN_TEST_HOST, else the first test Mac
#   --base <ref>    compare with this instead of dev
#   --lint          check PlainUITests/features.json, the Check and Wide plans, quarantine.txt,
#                   the fixed sleeps in tests (scripts/lib/test-sleeps.txt), Plain Team's help
#                   (scripts/help-lint.py), no AI provider's name (scripts/provider-name-lint.py), the String Catalog (scripts/l10n.py lint),
#                   no unchecked bridged-animation completion (scripts/lib/bridged_completion_lint.py),
#                   Plain Team's retrieval gate (Go; in a lane only when tools/plain-friends or
#                   docs/help changed, always with --merge and --all), and run the own tests of the job queue (scripts/lib/plain-remote-test.zsh: fake
#                   hosts, about a minute) and of the simulator sets (scripts/lib/sim-test.zsh)
#   --status [rev]  whether rev (default HEAD) has a green tier-2 result; scripts/testflight.sh asks
#
# --merge also says when Plain Team's prompt, model or help changed: the smoke eval then runs on dev
# after the merge, and production's AI stays off until it is recorded; TestFlight never waits for it
# (docs/testing.md, "Plain Team's eval").
#
# The lane (the job's folder on the test Mac) is PLAIN_LANE or this checkout's folder name.
# Simulators come from the Mac's set (scripts/lib/sim.zsh). Results come back to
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
    -h|--help) sed -n '2,28p' $0; exit 0 ;;
    *) print -u2 "check.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done

log_file=$(git rev-parse --git-common-dir)/plain-check.log
log_file=${log_file:A}

# --status: a warning, never a failure. Green = a passing tier-2/3 check.sh run of the same tree
# (docs/testing.md, "Where results go").
if (( want_status )); then
  sha=$(git rev-parse --verify "$status_rev^{commit}") tree=$(git rev-parse "$status_rev^{tree}")
  if [[ -f $log_file ]] && awk -v t=$tree '$3 >= 2 && $4 == t && ($6 == "pass" || $6 == "flaky") { found = 1 } END { exit !found }' $log_file; then
    print "check: tier 2 passed for ${sha:0:10} (scripts/check.sh, $(awk -v t=$tree '$4 == t { d = $1 } END { print d }' $log_file))"
    exit 0
  fi
  print -u2 "warning: no green tier-2 result for ${sha:0:10}."
  print -u2 "  Run scripts/check.sh --merge on this commit (docs/testing.md)."
  exit 0
fi

if ! python3 scripts/lib/check_select.py --lint; then
  print -u2 "check.sh: fix PlainUITests/features.json, the plans or quarantine.txt first (docs/testing.md)"
  exit 2
fi
# Plain Team's help: the articles, their quoted control
# names, nothing internal, the compiled bundle up to date, and every control the code makes
# explained by an article (docs/help/coverage-code.tsv). The self-test proves rule 6 still fails
# on a gap row before the lint trusts it.
if ! python3 -I scripts/help-lint.py --self-test || ! python3 -I scripts/help-lint.py; then
  print -u2 "check.sh: fix docs/help first (scripts/help-lint.py; scripts/help-build.sh compiles the bundle)"
  exit 2
fi
# No AI provider's name in the app's strings or its shipped help (owner, 2026-12-10): the privacy
# policy names it. The self-test proves the matcher still finds a name before the lint trusts it.
if ! python3 -I scripts/provider-name-lint.py --self-test || ! python3 -I scripts/provider-name-lint.py; then
  print -u2 "check.sh: remove the provider's name (scripts/provider-name-lint.py; tools/plain-friends/assist/provider_names.txt)"
  exit 2
fi
# The offline retrieval gate: BM25 (the bot's own search over the committed bundle) must not
# fall below its recorded baseline (tools/plain-friends/eval/retrieval-baseline.json). The 98 %
# bar is on the deployed retrieval, measured on dev; the production bot checks it before its AI
# answers (plain-team check-config), never TestFlight.
# The gate reads only tools/plain-friends (the bot's code, its copy of the help, the cases and the
# baseline) and the help it is compiled from (docs/help). It costs about a minute of CPU, and it
# ran on this Mac, outside the queue, on every check.sh call (2026-12-17). So a lane's run (tier 1)
# skips it when none of those changed since the base (committed, uncommitted or new) and HEAD is
# past the base. It runs when the change can't be read (a queue snapshot has no dev branch), on
# the base itself, and always in tiers 2 and 3 (they run on dev after a merge, where the diff
# with dev is empty).
if ! python3 -I tools/plain-friends/eval/check_cases.py --self-test || ! python3 -I tools/plain-friends/eval/check_cases.py --all >/dev/null; then
  print -u2 "check.sh: fix Plain Team's eval cases: python3 -I tools/plain-friends/eval/check_cases.py --all"
  exit 2
fi
gate_base=${base:-dev}
git rev-parse --verify -q "$gate_base" >/dev/null || gate_base=origin/dev
gate_paths=(tools/plain-friends/ docs/help/)
run_gate=1
if (( tier == 1 )) && [[ $(git merge-base HEAD "$gate_base" 2>/dev/null) != $(git rev-parse HEAD) ]] \
    && gate_changed=$(git diff --name-only "$gate_base...HEAD" -- $gate_paths 2>/dev/null); then
  gate_changed+=$(git diff --name-only HEAD -- $gate_paths; git ls-files --others --exclude-standard -- $gate_paths)
  [[ -z $gate_changed ]] && run_gate=0
fi
if (( ! run_gate )); then
  print "retrieval gate: skipped (nothing in ${(j:, :)gate_paths} changed since $gate_base)"
elif ! command -v go >/dev/null; then
  print -u2 "check.sh: Go is needed for Plain Team's retrieval gate (brew install go)"
  exit 2
elif ! (cd tools/plain-friends && go test -count=1 ./eval/ >/dev/null); then
  print -u2 "check.sh: the retrieval gate failed (BM25 fell below its baseline): cd tools/plain-friends && go test -v ./eval/"
  exit 2
fi
# Fixed sleeps in tests only go down: a sleep before a check fails on a loaded test Mac.
python3 scripts/lib/test_sleeps.py || exit 2
# Every word Plain shows goes through the String Catalog, with its Spanish (docs/localization.md).
if ! python3 scripts/l10n.py lint; then
  print -u2 "check.sh: fix the strings first (scripts/l10n.py sync, then the Spanish; docs/localization.md)"
  exit 2
fi
# Site-setting stores and LiveBrowsingDataClearer in tests must not share NotificationCenter.default.
python3 scripts/lib/test_notices.py || exit 2
# A bridged animation's completion that does required work runs even when UIKit's SwiftUI bridge
# never calls it (Motion.ensured; docs/decisions.md, "Bridged completions").
python3 -I scripts/lib/bridged_completion_lint.py --self-test || exit 2
python3 -I scripts/lib/bridged_completion_lint.py || exit 2
# Deferred work in PlainKit and Plain must change the side pane only with `cause: .late(...)`.
pane_lint_start=$(date +%s)
python3 scripts/lib/pane_gate_lint.py || exit 2
echo "pane gate lint: $(( $(date +%s) - pane_lint_start )) s"
python3 scripts/lib/pane_gate_lint_test.py || exit 2
# A package test process that died is named CRASH, never FLAKY (scripts/lib/test_crashes.py).
python3 scripts/lib/test_crashes_test.py >/dev/null || { python3 scripts/lib/test_crashes_test.py; exit 2; }
# The TestFlight cut's phone gate: a failure stops the upload, a phone away goes on loudly.
zsh scripts/lib/phone-gate-test.zsh >/dev/null || { zsh scripts/lib/phone-gate-test.zsh; exit 2; }
# A 60 s wait on the simulator's SpringBoard restarts it; one on Plain never does (scripts/lib/system-stall.zsh).
zsh scripts/lib/system-stall-test.zsh >/dev/null || { print -u2 "check.sh: scripts/lib/system-stall-test.zsh failed"; exit 2; }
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
  # The TestFlight pipeline: what ships, the record on dev, Apple's side, the owner's secrets and what
  # the workflow must never hold. Made-up repositories and stand-ins; no network and no key.
  python3 scripts/lib/tf_rules_test.py > /dev/null 2>&1 || { python3 scripts/lib/tf_rules_test.py; exit 2; }
  node --test scripts/lib/tf-apple-test.mjs > /dev/null || { node --test scripts/lib/tf-apple-test.mjs; exit 2; }
  zsh scripts/lib/tf-secrets-test.zsh > /dev/null || { zsh scripts/lib/tf-secrets-test.zsh; exit 2; }
  zsh scripts/lib/tf-phone-test.zsh > /dev/null || { zsh scripts/lib/tf-phone-test.zsh; exit 2; }
  # The job queue's tests (fake hosts in a temp folder, no test Mac and no real slot) and the simulator
  # sets': minutes on a busy Mac, and they read nothing but scripts/. So the same scripts are tested once
  # a machine and system, and a pipeline run whose plan says PLAIN_TOOLS=same leaves them out.
  # `--lint --all` always runs them.
  tools_mark=${PLAIN_TOOLS_MARK:-$HOME/Library/Caches/plain-tools-passed}
  tools_now=$( { sw_vers; print -r -- $ZSH_VERSION; find scripts \( -type f -o -type l \) ! -name local.env ! -path '*/__pycache__/*' -print0 | LC_ALL=C sort -z | xargs -0 sh -c 'shasum "$@" && stat -L -f "%Lp %N" "$@"' sh; } 2>/dev/null | shasum | cut -c1-40)
  if (( tier == 1 )) && [[ ${GITHUB_ACTIONS:-} == true && ${PLAIN_TOOLS:-} == same ]]; then
    print "the tools' own tests: skipped (scripts/ is as in the last build)"
  elif (( tier == 1 )) && [[ -z ${GITHUB_ACTIONS:-} && -n $tools_now && -f $tools_mark && $(<$tools_mark) == $tools_now ]]; then
    print "the tools' own tests: skipped (this scripts/ passed them on this Mac)"
  else
    unset PLAIN_REMOTE_UNDER_TEST PLAIN_REMOTE_OLD PLAIN_SIM_UNDER_TEST
    zsh scripts/lib/plain-remote-test.zsh || { print -u2 "check.sh: the job queue's tests failed (scripts/lib/plain-remote-test.zsh)"; exit 2; }
    zsh scripts/lib/sim-test.zsh > /dev/null || { zsh scripts/lib/sim-test.zsh; exit 2; }
    [[ -n ${GITHUB_ACTIONS:-} ]] || { mkdir -p ${tools_mark:h} && print -r -- $tools_now > $tools_mark; }
  fi
  print "check lint: ok"; exit 0
fi

# Tier 2 only: a change to Plain Team's prompt, model or help is evaluated live once it is on dev:
# the smoke eval runs through the dev bot, which serves only what is deployed there, so it cannot
# run before the merge. Offline, the retrieval gate and help-eval already ran (--lint).
# Production's AI stays off until the last passing smoke and retrieval records match what the bot
# runs (plain-team check-config); they never block a TestFlight build.
if (( tier == 2 )); then
  eval_paths=(tools/plain-friends/assist/ tools/plain-friends/help/ docs/help/)
  touched=$( { git diff --name-only "${base:-dev}...HEAD"; git status --porcelain --untracked-files=all | cut -c4-; } \
    | grep -E "^(${(j:|:)eval_paths})" || true)
  [[ -n $touched ]] && print "check: Plain Team's prompt, model or help changed: once dev is deployed, run the smoke eval (go -C tools/plain-friends run ./cmd/plain-team-eval -suite smoke -record-smoke) and commit tools/plain-friends/eval/last-smoke.json, then the retrieval run (-retrieval -mode bm25 -record) and commit last-retrieval.json; production's AI stays off until both match (TestFlight never waits)"
fi

# host: a test Mac's alias or local (this Mac, through the queue); ssh_host: what rsync gets.
if [[ -z $host ]]; then hosts=$(build_hosts) || exit 2; host=${${(f)hosts}[1]%% *}; fi
if [[ $host == local ]]; then
  ssh_host=""
else
  resolved=$(build_host $host) || { print -u2 "check.sh: --host is a test Mac or local"; exit 2; }
  host=${resolved%% *} ssh_host=${resolved#* }
fi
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
# Forward PLAIN_SIM_RESET and PLAIN_XCODEBUILD_IDLE to remote runs; never forward PLAIN_SIM_SET
# or PLAIN_SIM_SETS (jobs that need a specific set say so themselves).
sim_reset_env=""
if [[ -n ${PLAIN_SIM_RESET:-} ]]; then
  [[ $PLAIN_SIM_RESET == (restore|erase) ]] || {
    print -u2 "check.sh: PLAIN_SIM_RESET must be restore or erase (got $PLAIN_SIM_RESET)"
    exit 2
  }
  sim_reset_env="PLAIN_SIM_RESET=$PLAIN_SIM_RESET "
fi
xcb_idle_env=""
if [[ -n ${PLAIN_XCODEBUILD_IDLE:-} ]]; then
  if [[ ! $PLAIN_XCODEBUILD_IDLE =~ '^[1-9][0-9]*$' ]] || (( PLAIN_XCODEBUILD_IDLE <= 300 )); then
    print -u2 "check.sh: PLAIN_XCODEBUILD_IDLE must be an integer greater than 300 (got $PLAIN_XCODEBUILD_IDLE)"
    exit 2
  fi
  xcb_idle_env="PLAIN_XCODEBUILD_IDLE=$PLAIN_XCODEBUILD_IDLE "
fi
if [[ $host == local ]]; then
  # Local jobs run in this checkout with no snapshot commit: record the commit tree only when the
  # worktree is clean, so dirty local runs are never recorded for --status.
  tree_cmd='s=$(git status --porcelain 2>/dev/null) && [[ -z $s ]] && git rev-parse '\''HEAD^{tree}'\'' 2>/dev/null || print dirty'
else
  tree_cmd="git rev-parse 'HEAD^{tree}' 2>/dev/null"
fi
cmd="print -r -- \"plain-check tree \$($tree_cmd)\"; rm -rf build/test && mkdir -p build/test && rc=0"
for r in ${(f)"$(jq -c '.runs[]' <<<$plan)"}; do
  args=(${(qq)${(f)"$(jq -r '.[]' <<<$r)"}})
  cmd+="; ${sim_reset_env}${xcb_idle_env}scripts/test.sh ${(j: :)args} || rc=1"
done
cmd+='; exit $rc'
# The job's kind for the queue: build when no run starts a simulator (macOS package tests only),
# so it may take a host's build-only slot (PLAIN_SIM_SLOTS, e.g. mac2=1, local=1; docs/testing.md).
jobkind=build
for r in ${(f)"$(jq -c '.runs[]' <<<$plan)"}; do
  jq -e 'index("--no-ui") != null and index("--package-ios") == null' <<<$r >/dev/null || jobkind=sim
done

# Tier 3 only: the countdown model at its full cap (about an hour, docs/testing.md, "The countdown
# model") as its own build job pinned to test Mac 2, so it never holds a simulator slot or this Mac.
cd_host=${PLAIN_COUNTDOWN_HOST:-mac2}
cd_cmd='cd Packages/PlainKit && PLAIN_COUNTDOWN_MODEL=full swift test --filter CountdownModelTests'

if (( dry )); then
  print "why:"
  jq -r '.reasons[] | "  " + .' <<<$plan
  print "job on $host, lane $lane, kind ${PLAIN_REMOTE_KIND:-$jobkind}:"
  print -r -- "  $cmd"
  (( tier == 3 )) && print "countdown model, full cap: a build job on $cd_host, lane $lane-countdown"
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
cdlog=$(mktemp -t plain-check-countdown)
cd_pid=""
trap 'rm -f $joblog $cdlog; [[ -n $cd_pid ]] && kill $cd_pid 2>/dev/null' EXIT
if (( tier == 3 )); then
  print "check: countdown model, full cap: its own build job on $cd_host (lane $lane-countdown)"
  PLAIN_REMOTE_KIND=build $queue $cd_host $lane-countdown "$cd_cmd" > $cdlog 2>&1 &
  cd_pid=$!
fi
# The queue's status, not tee's (and not that of a `|| true`, which would reset pipestatus).
PLAIN_REMOTE_KIND=${PLAIN_REMOTE_KIND:-$jobkind} $queue $host $lane "$cmd" 2>&1 | tee $joblog && rc=0 || rc=${pipestatus[1]}
if [[ -n $cd_pid ]]; then
  cd_rc=0
  wait $cd_pid || cd_rc=$?
  cd_pid=""
  (( cd_rc )) && rc=1
fi
lane_tree=$(sed -n 's/^plain-check tree //p' $joblog | head -1)
took=$(( SECONDS - start ))

out=build/check/$(date +%Y%m%d-%H%M%S)
mkdir -p $out
excl=(--exclude '*.xcresult')
(( rc )) && excl=()
if [[ $host == local ]]; then
  rsync -a $excl build/test/ "$out/" 2>/dev/null \
    || print -u2 "check.sh: could not copy the results from build/test"
else
  rsync -az $excl "$ssh_host:plain-lanes/$lane/build/test/" "$out/" 2>/dev/null \
    || print -u2 "check.sh: could not copy the results from $host:plain-lanes/$lane/build/test"
fi
ln -sfn ${out:t} build/check/latest
if (( tier == 3 )); then
  cp $cdlog $out/countdown-full.log
  if (( cd_rc )); then
    print "FAIL countdown model, full cap on $cd_host (exit $cd_rc): $out/countdown-full.log" >> $out/summary.txt
  else
    print "PASS countdown model, full cap on $cd_host" >> $out/summary.txt
  fi
fi
if [[ -s $out/flaky.txt ]]; then
  sed "s/^/$(date +%Y-%m-%dT%H:%M) $lane $(git rev-parse --short HEAD) /" $out/flaky.txt >> build/flaky.log
fi

result=pass
# No summary back from the test Mac: nothing can be confirmed, so it is not a pass.
if (( ! rc )) && [[ ! -f $out/summary.txt ]]; then
  print -u2 "check.sh: the run's summary did not come back from $host: the result cannot be confirmed"
  rc=1
fi
(( rc )) && result=fail
[[ $result == pass && -s $out/flaky.txt ]] && result=flaky
# Every step skipped all its tests: not a failure, never a pass.
[[ $result == pass && -f $out/summary.txt ]] && grep -q '^SKIPPED' $out/summary.txt \
  && ! grep -q '^PASS' $out/summary.txt && result=skipped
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
[[ -f $out/summary.txt ]] && grep -E '^(CRASH|FAIL|FLAKY|SKIPPED|KEY-SKIPPED)|^  ' $out/summary.txt || true
print "check: ${(U)result} (tier $tier) in $(( took / 60 ))m $(( took % 60 ))s on $host"
print "  results: $out (summary.txt, logs$( (( rc )) && print ", result bundles"))"
if (( ! rc )); then
  if [[ $host == local ]]; then
    print "  result bundles: build/test/"
  else
    print "  result bundles: on $host, ~/plain-lanes/$lane/build/test/"
  fi
fi
[[ $result == flaky ]] && print "  flaky tests are logged in build/flaky.log; one that flakes twice in a week goes in PlainUITests/quarantine.txt"
exit $rc
