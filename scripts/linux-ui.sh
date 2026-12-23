#!/bin/zsh
# UI tests on the Linux test box (x86sim on an x86-64 Linux PC; tests only, owner 2026-12-16), with
# every red result left to a Mac before it counts. Runs as the queue's `linux` host:
#
#   ~/.claude/scripts/plain-remote.zsh linux <lane> 'scripts/linux-ui.sh --plan Check'
#
#   --plan <name>   Check (default) or Smoke, on the iPhone 17
#   --only <id>     run only these (PlainUITests/Class[/test], PlainTests/Class[/test]); repeatable
#   --skip <id>     never these; repeatable
#
# What a job does:
# 1. Builds for testing in the first build slot that frees (this Mac's or a test Mac's), through the
#    queue, and archives the products in that same job: the box compiles nothing.
# 2. Copies the products and the lane's tracked sources to the box (tests read fixtures by
#    #filePath). Only git-tracked files go: nothing local, no key, no scripts/local.env.
# 3. Runs there, split over the box's phones, only what scripts/linux-sim/tests.txt allows.
# 4. Ends there. The queue holds the box's lock while this script runs, so it never waits for a Mac:
#    what a Mac must still run (what tests.txt keeps on the Macs, every red, every test the box did
#    not reach) is named in the result, with the exact command that queues it as a job of its own.
# 5. Writes build/test/summary.txt. NEEDS-MAC is not a pass: the job exits 1, and only that Mac
#    job's own result settles those tests. Exit 0 only when the box ran everything and none was red.
#
# When the box is away (in Windows, off) the queue sends the job to a test Mac (PLAIN_LINUX_FALLBACK,
# default auto:mac1), and this script runs scripts/test.sh there for the same tests. When it stops
# answering during the job, nothing of its run counts: NEEDS-MAC names all of it.
set -euo pipefail
zmodload zsh/datetime
source "${0:A:h}/lib/common.zsh"

plan=Check only=() skip=()
while (( $# )); do
  case $1 in
    --plan) plan=$2; shift ;;
    --only) only+=($2); shift ;;
    --skip) skip+=($2); shift ;;
    -h|--help) sed -n '2,26p' $0; exit 0 ;;
    *) print -u2 "linux-ui.sh: unknown argument $1 (see --help)"; exit 2 ;;
  esac
  shift
done
[[ $plan == (Check|Smoke) ]] || { print -u2 "linux-ui.sh: --plan Check or Smoke"; exit 2; }
# test.sh's arguments for these ids (none: the plan's own selection), quoted for a command line.
mac_args() { local a=(--swift none --plan $plan --devices 17) i; for i in "$@"; do a+=(--only $i); done; for i in $skip; do a+=(--skip $i); done; print -r -- "${(j: :)${(q)a[@]}}"; }

if [[ ${PLAIN_ON_LINUX:-} != 1 ]]; then
  # Not on the box (it was away): the same tests on this Mac's simulator.
  eval "exec scripts/test.sh $(mac_args $only)"
fi

lane=${PLAIN_LANE:-${ROOT:t}}
L=${PLAIN_LINUX_HOST:?the queue sets PLAIN_LINUX_HOST}
queue=${PLAIN_REMOTE_QUEUE:-$HOME/.claude/scripts/plain-remote.zsh}
# The build takes whichever build slot frees first, this Mac's included (auto:mac2: this Mac,
# then test Mac 2, then the others).
build_host=${PLAIN_LINUX_BUILD_HOST:-auto:mac2}
fallback=${PLAIN_LINUX_FALLBACK:-auto:mac1}
label="UI $plan on iPhone 17 (linux)"
mkdir -p build/test
summary=build/test/summary.txt
rm -f $summary   # an earlier job's result is never this one's
lines=()
note() { lines+=("$*"); print -r -- "$*"; }
t0=$EPOCHSECONDS
ssh_l=(ssh -o ConnectTimeout=10 -o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=6 $L)
token=$$-$EPOCHSECONDS

# The command that queues these ids (none: the plan's own selection) on a Mac, as its own job.
mac_job() {
  print -r -- "PLAIN_REMOTE_KIND=sim ${(q)queue} $fallback $lane ${(qq)$(print -r -- "scripts/test.sh $(mac_args "$@")")}"
}
# The end of a job that leaves tests to a Mac: $1 why, then their ids (none: the whole selection).
needs_mac() {
  local why=$1 i; shift
  note "NEEDS-MAC $label: $why. Not a pass; queue this from the worktree:"
  note "  $(mac_job "$@")"
  print -l -- $lines >$summary
  exit 1
}
to_mac() { needs_mac "$1, so nothing ran there" $only; }
# The box may have gone (Windows, off) while this job waited for its lock.
perl -e 'alarm shift; exec @ARGV' 20 $ssh_l 'test -x "$HOME/plain-linux-sim/bin/x86sim"' </dev/null >/dev/null 2>&1 \
  || to_mac "the Linux box is away"

# 1. Build on a Mac; the products are archived in the same job, so no later build of the lane can
#    change them before they are copied. The queue's own last line says which Mac built them.
blog=build/test/linux-build-$token.log
if ! PLAIN_REMOTE_KIND=build zsh $queue $build_host $lane \
    "scripts/build.sh && tar -cf build/linux-products-$token.tar --exclude='*.dSYM' -C build/sim/Build/Products ." 2>&1 | tee $blog; then
  note "FAIL $label: the build failed ($blog)"
  print -l -- $lines >$summary
  exit 1
fi
built_on=$(sed -n 's/^plain-remote: \([A-Za-z0-9._-]*\) slot .*/\1/p' $blog | tail -1)
rm -f $blog
tarball=build/linux-products-$token.tar
case $built_on in
  local) fetch=(cat $tarball) cleanup=(rm -f $tarball) ;;   # this Mac's slot ran in this worktree
  '') to_mac "the build's host is unknown" ;;
  *) resolved=$(zsh $queue --resolve $built_on) || to_mac "the build's host $built_on is no test Mac"
     read -r _ bssh <<<"$resolved"
     [[ -n $bssh ]] || to_mac "the build's host $built_on has no ssh name"
     fetch=(ssh $bssh "cat plain-lanes/$lane/$tarball") cleanup=(ssh $bssh "rm -f plain-lanes/$lane/$tarball") ;;
esac

# 2. Products and tracked sources to the box (each replaces the old copy whole).
d=plain-linux-sim/products/$lane
{ $fetch; local_rc=$?; $cleanup >/dev/null 2>&1; exit $local_rc; } \
  | $ssh_l "rm -rf $d.new && mkdir -p $d.new && tar -xf - -C $d.new && test -n \"\$(ls $d.new/*.xctestrun 2>/dev/null)\" && rm -rf $d && mv $d.new $d" \
  || to_mac "the products could not be copied to the box"
# Tests read fixtures by #filePath, the build's own folder: on a test Mac ~/plain-lanes/<lane>, on
# this Mac this worktree. On the box /Users/<user> leads to ~/plain-linux-sim/home-view
# (scripts/linux-sim/setup.sh), never to the box's real home: plain-lanes there is the box's
# ~/plain-lanes, anything else is a copy under home-view.
if [[ $built_on != local ]]; then srcdir=plain-lanes/$lane
elif [[ ${ROOT#$HOME/} == plain-lanes/* ]]; then srcdir=${ROOT#$HOME/}   # the view's plain-lanes is the box's
else srcdir=plain-linux-sim/home-view/${ROOT#$HOME/}; fi
[[ $srcdir != plain-linux-sim/home-view//* && $srcdir != plain-linux-sim/home-view/$ROOT ]] || to_mac "this worktree is not under the home folder"
$ssh_l "rm -rf ${(q)srcdir} && mkdir -p ${(q)srcdir} plain-linux-sim/jobs/$lane" || to_mac "the box stopped answering"
git ls-files -z | rsync -a --from0 --files-from=- ./ $L:${(q)srcdir}/ || to_mac "the sources could not be copied to the box"

# 3. The run on the box. Its stream must end with END, or none of it counts.
job=build/test/linux-job-$token.txt
{ for i in $only; do print "only $i"; done; for i in $skip; do print "skip $i"; done
  grep -E '^(linux|mac) ' scripts/linux-sim/tests.txt || true; } >$job
scp -q -o ConnectTimeout=10 -o BatchMode=yes scripts/linux-sim/remote-run.sh $job $L:plain-linux-sim/jobs/$lane/ \
  || { rm -f $job; to_mac "the box stopped answering"; }
rm -f $job
out=build/test/linux-$plan.txt
rc=0
: >$out
$ssh_l "bash plain-linux-sim/jobs/$lane/remote-run.sh $lane $plan plain-linux-sim/jobs/$lane/${job:t}" >$out 2>build/test/linux-$plan.err &
boxpid=$!
wait $boxpid || rc=$?
grep '^NOTE ' $out | sed 's/^NOTE /linux: /' || true
typeset -A res rank=(pass 0 skip 1 notrun 2 fail 3)
mac_ids=() complete=0
while read -r w a b c; do
  case $w in
    # A test reported twice keeps its worst result (fail, notrun, skip, pass): a fail is never
    # undone by a later pass.
    RESULT) (( ${rank[$a]:-3} > ${rank[${res[$b]:-pass}]:-0} || ! ${+res[$b]} )) && res[$b]=$a ;;
    MAC) mac_ids+=($a) ;;
    END) complete=1 ;;
  esac
done <$out
if (( rc != 0 || ! complete )); then
  # The box's run is incomplete: nothing of it counts.
  needs_mac "the box's run did not finish (exit $rc, build/test/linux-$plan.err), so none of it counts" $only
fi
red=() notrun=() passed=0 skipped=0
for i in ${(ko)res}; do
  case ${res[$i]} in
    pass) passed=$(( passed + 1 )) ;;
    skip) skipped=$(( skipped + 1 )) ;;
    fail) red+=($i) ;;
    *) notrun+=($i) ;;
  esac
done

# 4 and 5. The result.
secs=$(( EPOCHSECONDS - t0 ))
again=($red $notrun $mac_ids)
if (( ${#again} )); then
  note "BOX $label: $passed passed, $skipped skipped, ${#red} red, ${#notrun} not reached, ${#mac_ids} kept for a Mac, ${secs}s ($out)"
  for i in $red; do note "  red: $i"; done
  for i in $notrun; do note "  not reached: $i"; done
  for i in $mac_ids; do note "  Mac only: $i"; done
  needs_mac "${#again} of these need a Mac" $again
elif (( passed > 0 )); then
  note "PASS $label: $passed passed, $skipped skipped, ${secs}s ($out)"
elif (( skipped > 0 )); then
  note "SKIPPED $label: all $skipped tests skipped themselves, ${secs}s ($out)"
else
  note "FAIL $label: the box reported no test ($out)"
  print -l -- $lines >$summary
  exit 1
fi
print -l -- $lines >$summary
