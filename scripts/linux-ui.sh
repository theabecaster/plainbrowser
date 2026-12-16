#!/bin/zsh
# UI tests on the Linux test box (x86sim on an x86-64 Linux PC; tests only, owner 2026-12-16), with
# every red result checked on a Mac before it counts. Runs as the queue's `linux` host:
#
#   ~/.claude/scripts/plain-remote.zsh linux <lane> 'scripts/linux-ui.sh --plan Check'
#
#   --plan <name>   Check (default) or Smoke, on the iPhone 17
#   --only <id>     run only these (PlainUITests/Class[/test], PlainTests/Class[/test]); repeatable
#   --skip <id>     never these; repeatable
#
# What a job does:
# 1. Builds for testing on a test Mac's build slot, through the queue (scripts/build.sh): the box
#    compiles nothing.
# 2. Copies the products and the lane's sources to the box (tests read fixtures by #filePath).
# 3. Runs there, split over the box's phones: only the classes scripts/linux-sim/tests.txt allows.
# 4. Reruns on a Mac, through the queue in the same job: every red, every test the box did not
#    reach, and everything tests.txt keeps on the Macs.
# 5. Writes build/test/summary.txt as scripts/test.sh does. A test red on the box and green on the
#    Mac is listed as LINUX-ONLY, not a failure. Exit 0 only when nothing failed on a Mac.
#
# When the box is away (in Windows, off), the queue sends this same command to a test Mac within
# seconds, without PLAIN_ON_LINUX: it then runs scripts/test.sh there for the same tests.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

plan=Check only=() skip=()
while (( $# )); do
  case $1 in
    --plan) plan=$2; shift ;;
    --only) only+=($2); shift ;;
    --skip) skip+=($2); shift ;;
    -h|--help) sed -n '2,24p' $0; exit 0 ;;
    *) print -u2 "linux-ui.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done
[[ $plan == (Check|Smoke) ]] || { print -u2 "linux-ui.sh: --plan Check or Smoke"; exit 2; }
mac_args() { local a=(--swift none --plan $plan --devices 17) i; for i in "$@"; do a+=(--only $i); done; for i in $skip; do a+=(--skip $i); done; print -r -- "${(q)a[@]}"; }

if [[ ${PLAIN_ON_LINUX:-} != 1 ]]; then
  # Not on the box: the same tests on this Mac's simulator.
  eval "exec scripts/test.sh $(mac_args $only)"
fi

lane=${PLAIN_LANE:-${ROOT:t}}
L=${PLAIN_LINUX_HOST:?the queue sets PLAIN_LINUX_HOST}
queue=${PLAIN_REMOTE_QUEUE:-$HOME/.claude/scripts/plain-remote.zsh}
build_host=${PLAIN_LINUX_BUILD_HOST:-mac2}
fallback=${PLAIN_LINUX_FALLBACK:-auto:mac1}
label="UI $plan on iPhone 17 (linux)"
mkdir -p build/test
summary=build/test/summary.txt
note() { print -r -- "$*" | tee -a $summary; }
t0=$EPOCHSECONDS
ssh_l=(ssh -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=6 $L)

# 1. Build on a Mac.
if ! PLAIN_REMOTE_KIND=build zsh $queue $build_host $lane 'scripts/build.sh'; then
  note "FAIL $label: the build failed on $build_host"
  exit 1
fi
read -r _ bssh <<<"$(zsh $queue --resolve $build_host)"

# 2. Products and sources to the box (a new copy replaces the old one whole).
d=plain-linux-sim/products/$lane
ssh $bssh "cd plain-lanes/$lane/build/sim/Build/Products && tar -cf - --exclude='*.dSYM' ." \
  | $ssh_l "rm -rf $d.new && mkdir -p $d.new && tar -xf - -C $d.new && rm -rf $d && mv $d.new $d" \
  || { note "FAIL $label: could not copy the products from $build_host to the box"; exit 1; }
$ssh_l "mkdir -p plain-lanes/$lane plain-linux-sim/jobs/$lane"
rsync -a --delete --exclude .git --exclude build --exclude .build --exclude .claude \
  --exclude scripts/local.env --exclude Config/Signing.local.xcconfig ./ $L:plain-lanes/$lane/ \
  || { note "FAIL $label: could not copy the sources to the box"; exit 1; }

# 3. The run on the box.
job=$(mktemp -t plain-linux-job) || exit 1
{ for i in $only; do print "only $i"; done; for i in $skip; do print "skip $i"; done
  grep -E '^(linux|mac) ' scripts/linux-sim/tests.txt || true; } >$job
scp -q scripts/linux-sim/remote-run.sh $job $L:plain-linux-sim/jobs/$lane/ \
  || { rm -f $job; note "FAIL $label: could not reach the box"; exit 1; }
out=build/test/linux-$plan.txt
rc=0
$ssh_l "bash plain-linux-sim/jobs/$lane/remote-run.sh $lane $plan plain-linux-sim/jobs/$lane/${job:t}" >$out 2>build/test/linux-$plan.err || rc=$?
rm -f $job
grep '^NOTE ' $out | sed 's/^NOTE /linux: /' || true
typeset -A res
mac_ids=() passed=0 skipped=0
while read -r w r i s; do
  case $w in
    RESULT) res[$i]=$r; [[ $r == pass ]] && passed=$(( passed + 1 )); [[ $r == skip ]] && skipped=$(( skipped + 1 )) ;;
    MAC) mac_ids+=($r) ;;
  esac
done <$out
red=() notrun=()
for i in ${(k)res}; do
  [[ ${res[$i]} == fail ]] && red+=($i)
  [[ ${res[$i]} == notrun ]] && notrun+=($i)
done
if (( rc != 0 )) && (( ${#res} == 0 )); then
  # The box could not run the job: all of it on a Mac.
  note "linux: the box could not run the job (exit $rc, build/test/linux-$plan.err): all of it on a Mac"
  if (( ${#only} )); then mac_ids=($only); else all_on_mac=1; fi
fi

# 4. A Mac reruns the reds, the tests the box did not reach, and the Mac-only ones.
again=(${(o)red} ${(o)notrun} ${(o)mac_ids})
mac_rc=0 mac_out=build/test/linux-$plan-mac.txt
: >$mac_out
if (( ${all_on_mac:-0} )) || (( ${#again} )); then
  if (( ${all_on_mac:-0} )); then margs=$(mac_args); else margs=$(mac_args $again); fi
  zsh $queue $fallback $lane "scripts/test.sh $margs" >$mac_out 2>&1 || mac_rc=$?
fi
# The Mac's own failures, by id (scripts/test.sh lists them indented under its FAIL lines).
mac_failed=(${${(f)"$(awk '/^FAIL /{f=1; next} /^(PASS|FLAKY|SKIPPED) /{f=0} f && /^  [A-Za-z]/{print $1}' $mac_out)"}:#})
mac_lines=(${${(f)"$(grep -E '^(PASS|FAIL|FLAKY|SKIPPED) ' $mac_out || true)"}:#})

# 5. The summary.
secs=$(( EPOCHSECONDS - t0 ))
confirmed=() linux_only=()
for i in $red; do
  if (( ${mac_failed[(Ie)$i]} )) || (( mac_rc != 0 && ! ${#mac_lines} )); then confirmed+=($i); else linux_only+=($i); fi
done
if (( ${#res} )); then
  if (( ${#red} == 0 && ${#notrun} == 0 )); then
    note "PASS $label: $passed passed, $skipped skipped, ${secs}s (build/test/linux-$plan.txt)"
  else
    note "FAIL $label: ${#red} failed, ${#notrun} not run here, $passed passed; reds and the rest rerun on a Mac (build/test/linux-$plan.txt)"
    print -l -- ${red/#/  } ${notrun/#/  } | tee -a $summary
  fi
fi
(( ${#linux_only} )) && { note "LINUX-ONLY $label: ${#linux_only} red on the box, green on a Mac (not failures)"; print -l -- ${linux_only/#/  } | tee -a $summary; }
(( ${#confirmed} )) && { note "FAIL $label: ${#confirmed} red on the box and on a Mac"; print -l -- ${confirmed/#/  } | tee -a $summary; }
for l in $mac_lines; do note "${l%% *} (Mac) ${l#* }"; done
if (( mac_rc != 0 )) && (( ! ${#mac_lines} )); then
  note "FAIL $label: the Mac rerun did not report ($mac_out)"
fi
(( mac_rc == 0 )) || exit 1
exit 0
