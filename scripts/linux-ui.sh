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
# 1. Builds for testing in the first build slot that frees (this Mac's or a test Mac's), through the
#    queue, and archives the products in that same job: the box compiles nothing.
# 2. Copies the products and the lane's tracked sources to the box (tests read fixtures by
#    #filePath). Only git-tracked files go: nothing local, no key, no scripts/local.env.
# 3. Runs there, split over the box's phones, only what scripts/linux-sim/tests.txt allows.
# 4. Runs on a Mac, through the queue in the same job: everything tests.txt keeps on the Macs, from
#    the moment the box has split the work (at the same time as the box), then every red and every
#    test the box did not reach.
# 5. Writes build/test/summary.txt with test.sh's lines. A test red on the box counts as LINUX-ONLY
#    (listed, not a failure) only when the Mac ran it and it passed there; red on both is a
#    failure; red on the box with no Mac result is a failure too. Exit 0 only when nothing failed.
#
# When the box is away (in Windows, off), or stops answering before the run, the job goes to a test
# Mac (PLAIN_LINUX_FALLBACK, default auto:mac1) and runs scripts/test.sh there for the same tests.
set -euo pipefail
zmodload zsh/datetime
source "${0:A:h}/lib/common.zsh"

orig=("$@")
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
lines=()
note() { lines+=("$*"); print -r -- "$*"; }
t0=$EPOCHSECONDS
ssh_l=(ssh -o ConnectTimeout=10 -o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=6 $L)
token=$$-$EPOCHSECONDS

# The whole job on a Mac, as when the box is away: the queue's fallback, without PLAIN_ON_LINUX.
to_mac() {
  print -r -- "linux: $1: the job goes to $fallback" | tee $summary
  exec env -u PLAIN_ON_LINUX zsh $queue $fallback $lane "scripts/linux-ui.sh ${(j: :)${(q)orig[@]}}"
}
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
# The Mac's part (what tests.txt keeps on the Macs) starts as soon as the box has split the work,
# at the same time as the box's part: the job then ends with the slower of the two.
while kill -0 $boxpid 2>/dev/null && ! grep -q -x -E 'PLANNED|END' $out; do sleep 2; done
mac_cmd() { print -r -- "scripts/test.sh $1; rc=\$?; python3 scripts/linux-sim/mac-results.py build/test/$plan-17.xcresult build/test/$plan-17-rerun.xcresult; exit \$rc"; }
first_ids=(${${(f)"$(awk '$1 == "MAC" {print $2}' $out)"}:#})
mac_a=build/test/linux-$plan-mac-a.txt mac_b=build/test/linux-$plan-mac-b.txt
: >$mac_a; : >$mac_b
apid="" sent_a=()
if grep -q -x PLANNED $out && (( ${#first_ids} )); then
  env -u PLAIN_ON_LINUX zsh $queue $fallback $lane "$(mac_cmd "$(mac_args $first_ids)")" >$mac_a 2>&1 &
  apid=$! sent_a=($first_ids)
fi
wait $boxpid || rc=$?
grep '^NOTE ' $out | sed 's/^NOTE /linux: /' || true
typeset -A res rank=(pass 0 skip 1 notrun 2 fail 3)
mac_ids=() box_lost=() complete=0
while read -r w a b c; do
  case $w in
    # A test reported twice keeps its worst result (fail, notrun, skip, pass): a fail is never
    # undone by a later pass.
    RESULT) (( ${rank[$a]:-3} > ${rank[${res[$b]:-pass}]:-0} || ! ${+res[$b]} )) && res[$b]=$a ;;
    MAC) mac_ids+=($a) ;;
    END) complete=1 ;;
  esac
done <$out
all_on_mac=0
if (( rc != 0 || ! complete )); then
  # The box's run is incomplete: nothing of it counts, all of it runs on a Mac.
  print -r -- "linux: the box's run did not finish (exit $rc, build/test/linux-$plan.err): all of it on a Mac"
  res=() mac_ids=() box_lost=()
  if (( ${#only} )); then box_lost=($only); else all_on_mac=1; fi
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

# 4. A Mac runs the reds and the tests the box did not reach, after the Mac-only part (both are
#    the lane's jobs, so they never share a Mac's lane folder at once); each reports every test's
#    own outcome (scripts/linux-sim/mac-results.py).
mac_rc=0 rc_a=0 rc_b=0
[[ -z $apid ]] || { wait $apid || rc_a=$?; }
# A box run that did not finish sends all it was asked for (box_lost) to the Mac, even what the
# first Mac part already took; Mac-only ids the first part did not take go now.
again=($red $notrun $box_lost)
for i in $mac_ids; do (( ${sent_a[(Ie)$i]} )) || again+=($i); done
if (( all_on_mac || ${#again} )); then
  if (( all_on_mac )); then margs=$(mac_args); else margs=$(mac_args $again); fi
  env -u PLAIN_ON_LINUX zsh $queue $fallback $lane "$(mac_cmd "$margs")" >$mac_b 2>&1 || rc_b=$?
fi
mac_rc=$(( rc_a ? rc_a : rc_b ))
mac_out=build/test/linux-$plan-mac.txt
cat $mac_a $mac_b >$mac_out
typeset -A macres
mac_end=0
while read -r w a b; do
  [[ $w == MACRESULT ]] && macres[$b]=$a
  [[ $w == MACEND ]] && mac_end=1
done <$mac_b

# 5. The summary, written once (a test.sh run on this Mac may have written to it meanwhile).
secs=$(( EPOCHSECONDS - t0 ))
linux_only=() confirmed=() unresolved=()
for i in $red; do
  case ${macres[$i]:-} in
    pass) linux_only+=($i) ;;
    fail) confirmed+=($i) ;;
    *) unresolved+=($i) ;;
  esac
done
if (( ! all_on_mac )); then
  n=${#res}
  if (( ${#red} == 0 && ${#notrun} == 0 && passed > 0 )); then
    note "PASS $label: $passed passed, $skipped skipped, ${secs}s ($out)"
  elif (( ${#red} == 0 && ${#notrun} == 0 && n > 0 )); then
    note "SKIPPED $label: all $skipped tests skipped themselves, ${secs}s ($out)"
  elif (( n > 0 )); then
    note "RERUN $label: $passed passed, $skipped skipped, ${#red} red, ${#notrun} not reached here: those ran again on a Mac ($out)"
  fi
fi
if (( ${#linux_only} )); then
  note "LINUX-ONLY $label: ${#linux_only} red on the box, passed on a Mac (not failures)"
  for i in $linux_only; do note "  $i"; done
fi
if (( ${#confirmed} )); then
  note "FAIL $label: ${#confirmed} red on the box and on a Mac"
  for i in $confirmed; do note "  $i"; done
fi
if (( ${#unresolved} )); then
  note "FAIL $label: ${#unresolved} red on the box with no Mac result (skipped or not run there)"
  for i in $unresolved; do note "  $i"; done
fi
# The Mac's own lines, as test.sh wrote them (with the ids under each), once.
mac_lines=(${${(f)"$(awk '/^(PASS|FAIL|FLAKY|SKIPPED) /{k=1; print; next} k && /^  /{print; next} {k=0}' $mac_out)"}:#})
for l in $mac_lines; do
  if [[ $l == "  "* ]]; then lines+=("$l"); else lines+=("${l%% *} (Mac) ${l#* }"); fi
done
for part in a b; do
  f=build/test/linux-$plan-mac-$part.txt r=rc_$part
  if (( ${(P)r} != 0 )) && ! grep -q -E '^(PASS|FAIL|FLAKY|SKIPPED) ' $f; then
    note "FAIL $label: a Mac part failed (exit ${(P)r}) and did not report ($f)"
  fi
done
print -l -- $lines >$summary
cat $summary
(( mac_rc == 0 && ${#confirmed} == 0 && ${#unresolved} == 0 )) || exit 1
(( ${#red} == 0 || mac_end )) || exit 1
exit 0
