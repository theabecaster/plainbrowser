#!/bin/zsh
# The shared job queue: run Plain builds and tests on a test Mac instead of the owner's Mac.
# This file is the source of truth; scripts/install-plain-remote.sh copies it to
# ~/.claude/scripts/plain-remote.zsh, the path every session calls (docs/development.md, "Test Macs").
#
# usage: plain-remote.zsh <host> <lane> '<command>'
#   host: mac1 | mac2 -> that test Mac only (use when the job needs files that live only there)
#         auto:<mac1|mac2> -> this Mac's one local slot if free, else the first free slot on
#                             <preferred>, then on the other test Macs (shared queue)
#         local -> wait for this Mac's single slot (polled every 20 s)
#         device -> the test iPhone wired to this Mac (owner, 2026-12-07): one job at a time on
#                   the phone, its own lock (/tmp/plain-device.lock), run in the worktree. It does
#                   not take this Mac's slot. The job reads the phone's id from scripts/local.env.
#         duo -> the owner's iPhone Duo wired to this Mac (owner, 2026-12-08): same as device,
#                its own lock (/tmp/plain-duo.lock), PLAIN_PHONE=duo. Only when the owner says
#                it is free; Plain Dev only on it.
#         fold -> Device Hub fold/rotate jobs: this Mac's slot or mac1, whichever frees first
#   The test Macs are PLAIN_BUILD_HOSTS in scripts/local.env: "mac1=<ssh host> mac2=<ssh host>",
#   in the order jobs prefer them. A test Mac's ssh host name works as <host> too.
#   lane: a short name, letters, digits, . _ - only. Use ONE stable name per worktree (its folder
#         name) for all of its jobs: the lane folder keeps build/ (Xcode) and .build (SwiftPM)
#         between jobs, so every job after the first builds incrementally (2-4 s, not a 31 s
#         clean build). Do not delete the lane or its build/ after each job.
#   plain-remote.zsh --hosts            prints each test Mac: "<alias> <ssh host>", in order
#   plain-remote.zsh --resolve <host>   prints "<alias> <ssh host>" for an alias or ssh host name;
#                                       exit 1 when it is no test Mac
# Syncs the current git worktree to <host>:~/plain-lanes/<lane> (sources only: no build output,
# no .git, no .claude), snapshots it as a git repo there (scripts call git), copies the signing
# config, then runs <command> there under per-host slot locks: at most two jobs at a time per host.
# Waiting jobs take whichever slot frees first (polled every 20 s), not just slot 1.
# Bring results back with: rsync -az <ssh host>:plain-lanes/<lane>/<path> <local dest>
# Clean up when the lane's work is done (not after each job):
#   ssh <ssh host> 'rm -rf ~/plain-lanes/<lane>'  (and delete your plain-* sims there)
#   Lanes no job has used for 2 days are removed by the queue itself.
#
# Every job appends one line to the host's ~/plain-lanes/.queue.log (this Mac's slot:
# ~/Library/Logs/plain-queue.log), tab-separated:
#   lane host slot queued started ended wait_s run_s exit   (times: epoch seconds)
# and prints "plain-remote: <host> slot <n>: waited Xs, ran Ys, exit N" on stderr when it ends.
# <host> there is the alias (mac1, local, device), never a machine's name.
#
# Priority: PLAIN_PRIORITY=1 plain-remote.zsh ... marks this job as priority while it waits
#   (/tmp/plain-priority.<lane> on every host it may use). Other jobs skip a host whose
#   priority mark is not theirs and is under 3 h old, so the priority job gets the next slot.
#   The marks go as soon as the job starts (the one on its host from inside the slot), so a
#   running priority job never keeps other lanes off a host's other slot.
# A waiting job whose parent has gone (its lane ended) stops instead of running for nobody.
#
# Options for scripts (environment; the command line above never changes):
#   PLAIN_REMOTE_SLOTS=2   take both of the host's slots at once, or neither (a test Mac
#                          only; scripts/perf-ab.sh measures this way). Never holds one slot
#                          while waiting for the other.
#   PLAIN_REMOTE_SYNC=0    don't sync the worktree; the command runs in the host's home folder.
#   PLAIN_REMOTE_WAIT=<s>  stop waiting for a slot after <s> seconds: exit 75, nothing ran.
#   PLAIN_REMOTE_TRY=1     one round of tries only (exit 75 at once when every slot is taken).
set -uo pipefail
zmodload zsh/datetime
src=$(git rev-parse --show-toplevel 2>/dev/null) || src=""
# The main checkout (Config/Signing.local.xcconfig lives there, gitignored).
main=""
[[ -n $src ]] && main=$(git -C $src rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && main=${main:h}

# The test Macs: PLAIN_BUILD_HOSTS from the environment, else this checkout's scripts/local.env,
# else the main checkout's (gitignored; the repo names no machine). build_alias[i] is the name
# lanes and logs use, build_ssh[i] the ssh host it stands for.
build_alias=() build_ssh=()
load_build_hosts() {
  local v=${PLAIN_BUILD_HOSTS:-} f pair
  for f in ${src:+$src/scripts/local.env} ${main:+$main/scripts/local.env}; do
    [[ -n $v ]] && break
    [[ -f $f ]] && v=$(source $f >/dev/null 2>&1; print -r -- ${PLAIN_BUILD_HOSTS:-})
  done
  for pair in ${=v}; do
    if [[ ! $pair =~ '^[A-Za-z0-9._-]+=[A-Za-z0-9._@-]+$' || ${pair%%=*} == (local|device|duo|fold|auto*) ]]; then
      echo "plain-remote: PLAIN_BUILD_HOSTS takes alias=ssh-host pairs (letters, digits, . _ - @), separated by spaces" >&2; exit 2
    fi
    build_alias+=(${pair%%=*}) build_ssh+=(${pair#*=})
  done
}
# $1 an alias or an ssh host name -> its index in build_alias, or 0 when it is no test Mac.
build_index() {
  local i
  (( ${#build_alias} )) || { print 0; return; }
  for i in {1..${#build_alias}}; do [[ $1 == ${build_alias[i]} || $1 == ${build_ssh[i]} ]] && { print $i; return; }; done
  print 0
}
load_build_hosts
no_hosts="plain-remote: no test Macs: add PLAIN_BUILD_HOSTS to scripts/local.env (see scripts/local.env.example)"
if [[ ${1:-} == --hosts ]]; then
  (( ${#build_alias} )) || { echo $no_hosts >&2; exit 1; }
  for i in {1..${#build_alias}}; do print -r -- "${build_alias[i]} ${build_ssh[i]}"; done
  exit 0
fi
if [[ ${1:-} == --resolve ]]; then
  (( ${#build_alias} )) || { echo $no_hosts >&2; exit 1; }
  i=$(build_index "${2:-}"); (( i )) || { echo "plain-remote: that host is not a test Mac (${build_alias[*]})" >&2; exit 1; }
  print -r -- "${build_alias[i]} ${build_ssh[i]}"; exit 0
fi

if (( $# != 3 )); then sed -n '5,26p' ${0:A} | sed 's/^# \{0,1\}//' >&2; exit 2; fi
host=$1 lane=$2 cmd=$3
[[ $lane =~ '^[A-Za-z0-9._-]+$' ]] || { echo "plain-remote: the lane must be letters, digits, . _ -" >&2; exit 2; }
queued=$EPOCHSECONDS
slots=${PLAIN_REMOTE_SLOTS:-1} sync=${PLAIN_REMOTE_SYNC:-1}
wait_limit=${PLAIN_REMOTE_WAIT:-0} try_once=${PLAIN_REMOTE_TRY:-0}
[[ $slots == (1|2) && $wait_limit == <-> ]] || { echo "plain-remote: PLAIN_REMOTE_SLOTS is 1 or 2, PLAIN_REMOTE_WAIT seconds" >&2; exit 2; }
if (( sync )) && [[ -z $src ]]; then echo "plain-remote: run it inside a git worktree" >&2; exit 2; fi

# hosts: the ssh hosts this job may use, in order; label: what logs and messages call each one
# (the alias; "remote" for an ssh host PLAIN_BUILD_HOSTS does not list, never its name).
# shown: what messages call the <host> argument. fold runs on this Mac's slot or mac1 (the test
# Mac that can script Device Hub; the first one when no alias is mac1).
typeset -A label
hosts=()
[[ $host == fold ]] && host=auto:fold
if [[ $host == auto:* ]]; then
  pref=${host#auto:}
  if (( ! ${#build_alias} )); then
    # No PLAIN_BUILD_HOSTS anywhere yet: auto:<ssh host> tries that host only; fold, this Mac's
    # slot only (it can't tell which test Mac has Device Hub).
    if [[ $pref == fold ]]; then echo "plain-remote: no PLAIN_BUILD_HOSTS: fold waits for this Mac's slot only" >&2
    else hosts=($pref); fi
  else
    if [[ $pref == fold ]]; then i=${build_alias[(Ie)mac1]}; (( i )) || i=1; else i=$(build_index "$pref"); fi
    (( i )) || { echo "plain-remote: that host is not a test Mac (${build_alias[*]})" >&2; exit 2; }
    hosts=(${build_ssh[i]})
    [[ $pref == fold ]] || for h in $build_ssh; do (( ${hosts[(Ie)$h]} )) || hosts+=($h); done
  fi
elif [[ $host != (local|device|duo) ]]; then
  i=$(build_index "$host")
  if (( i )); then hosts=(${build_ssh[i]})
  elif (( ${#build_alias} )); then echo "plain-remote: that host is not a test Mac (${build_alias[*]}), local, device, duo, fold or auto:<test Mac>" >&2; exit 2
  else hosts=($host)  # no PLAIN_BUILD_HOSTS yet: an ssh host name, as before
  fi
fi
for h in $hosts; do i=$(build_index "$h"); label[$h]=${${build_alias[i]:-}:-remote}; done
case $host in
  local|device|duo) shown=$host ;;
  auto:fold) shown=fold ;;
  auto:*) shown=auto:${label[${hosts[1]}]} ;;
  *) shown=${label[${hosts[1]}]} ;;
esac
if (( slots == 2 )) && [[ $host == (local|device|duo|auto:*) ]]; then
  echo "plain-remote: PLAIN_REMOTE_SLOTS=2 needs one test Mac" >&2; exit 2
fi
prio=${PLAIN_PRIORITY:-0}
# For the queue's own tests only (scripts/lib/plain-remote-test.zsh): the folder that holds the
# locks, marks and tickets (on a remote host, the same variable there; ssh never sends it, so the
# test Macs always use /tmp), and the polling interval.
qtmp=${PLAIN_REMOTE_TMP:-/tmp} poll=${PLAIN_REMOTE_POLL:-20}
[[ $poll == <1-> ]] || { echo "plain-remote: PLAIN_REMOTE_POLL is whole seconds" >&2; exit 2; }
# 0 = no other lane holds priority on this host (the local check runs here, remote via ssh).
held_check='t=${PLAIN_REMOTE_TMP:-/tmp}; for f in "$t"/plain-priority.*; do [ -e "$f" ] || continue; [ "$f" = "$t/plain-priority.'"$lane"'" ] && continue; [ -n "$(find "$f" -mmin -180 2>/dev/null)" ] && exit 1; done; exit 0'

# Runs inside a slot (sh, the same on every Mac): drops this lane's priority mark on the host,
# runs the command in a login shell (for Homebrew's PATH), then logs the job.
# $1 slot, $2 folder (absolute, or under $HOME), $3 lane, $4 queued epoch, $5 command, $6 a path
# it creates when the job starts (so an exit 75 of the command itself is never read as "busy"),
# $7 the host's alias for the log and the last line (never the machine's own name).
inner='slot=$1 dir=$2 lane=$3 queued=$4 cmd=$5 ran=$6 label=${7:-host}
: >"$ran"
rm -f "${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null
case $dir in /*) ;; *) dir=$HOME/$dir ;; esac
if [ "$slot" = local ] || [ "$slot" = device ]; then log=$HOME/Library/Logs/plain-queue.log; else log=$HOME/plain-lanes/.queue.log; fi
start=$(date +%s)
# A lease while the job runs (.leases/<lane>.<pid>): the lane reaper never removes a lane with a
# live one. Taking and dropping it, and refreshing the lane mark, happen under the reaper lock, so
# the reaper sees either the lease or a fresh mark, never neither.
lease=""
reaplock() { /usr/bin/lockf -k -t 120 "${PLAIN_REMOTE_TMP:-/tmp}/plain-lanes-reap.lock" /bin/sh -c "$1" lease "$lease" "$dir"; }
release() {
  [ -n "$lease" ] || return 0
  reaplock '\''[ -f "$2/.plain-lane" ] && touch "$2/.plain-lane"; rm -f "$1"'\''
  lease=""
}
done_job() {
  release
  end=$(date +%s); h=$label
  mkdir -p "${log%/*}" 2>/dev/null
  printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$lane" "$h" "$slot" "$queued" "$start" "$end" $((start - queued)) $((end - start)) "$1" >>"$log" 2>/dev/null
  echo "plain-remote: $h slot $slot: waited $((start - queued))s, ran $((end - start))s, exit $1" >&2
}
trap "done_job 129; exit 129" HUP
trap "done_job 130; exit 130" INT
trap "done_job 143; exit 143" TERM
if [ "$slot" != local ] && [ "$slot" != device ]; then
  mkdir -p "$HOME/plain-lanes/.leases"
  lease=$HOME/plain-lanes/.leases/$lane.$$
  reaplock '\'': >"$1"; [ -f "$2/.plain-lane" ] && touch "$2/.plain-lane"; true'\'' || { lease=""; echo "plain-remote: no lease" >&2; exit 1; }
fi
cd "$dir" || { echo "plain-remote: no folder $dir" >&2; done_job 1; exit 1; }
zsh -lc "$cmd"; r=$?
trap - HUP INT TERM
done_job $r
exit $r'

# On a test Mac: takes a free slot (or both, $2 = 2) without waiting and runs inner there;
# exit 75 = no slot (lockf -t 0 exits 75 when the lock is taken) or the command's own 75: the job
# creates $3 when it starts, and the caller asks for it after a 75 (ran_remote), so any exit
# status of the command passes through unchanged.
# $1 inner, $2 slots, $3 the started-path, $4 the host's alias, then inner's folder, lane, queued,
# command
outer='inner=$1 n=$2 ran=${PLAIN_REMOTE_TMP:-/tmp}/$3 label=$4 t=${PLAIN_REMOTE_TMP:-/tmp}; shift 4
if [ "$n" = 2 ]; then
  /usr/bin/lockf -s -t 0 -k "$t/plain-sim-1.lock" /usr/bin/lockf -s -t 0 -k "$t/plain-sim-2.lock" /bin/sh -c "$inner" inner 1+2 "$@" "$ran" "$label"
  r=$?; [ $r -ne 75 ] && rm -f "$ran"; exit $r
fi
for s in 1 2; do /usr/bin/lockf -s -t 0 -k "$t/plain-sim-$s.lock" /bin/sh -c "$inner" inner $s "$@" "$ran" "$label"; r=$?
  [ $r -ne 75 ] && { rm -f "$ran"; exit $r; }; [ -e "$ran" ] && exit 75; done
exit 75'

marked=()
unmark() { for h in $marked; do if [[ $h == local ]]; then rm -f $qtmp/plain-priority.$lane; else ssh -o ConnectTimeout=10 "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; fi; done; }
# Before trying a free slot on <host>: drop the marks everywhere else (the job is about to start;
# the mark on <host> goes from inside its slot). After a lost race (75): put them back.
unmark_others() { (( prio )) || return 0; local keep=$1 h; for h in $marked; do [[ $h == $keep ]] && continue
  if [[ $h == local ]]; then rm -f $qtmp/plain-priority.$lane; else ssh -o ConnectTimeout=10 "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; fi; done; }
remark() { (( prio )) || return 0; local h; for h in $marked; do
  if [[ $h == local ]]; then touch $qtmp/plain-priority.$lane; else ssh -o ConnectTimeout=10 "$h" "touch \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; fi; done; }
orphaned() { [[ $(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ') == 1 ]]; }
gone() { orphaned && { echo "plain-remote: parent gone; not running" >&2; exit 1; }; return 0; }
# Called once per polling round: stop after PLAIN_REMOTE_TRY's one round or PLAIN_REMOTE_WAIT.
give_up() {
  if (( try_once )) || (( wait_limit && EPOCHSECONDS - queued >= wait_limit )); then
    echo "plain-remote: no free slot$( (( slots == 2 )) && echo s) on $shown after $(( EPOCHSECONDS - queued ))s; not run" >&2
    exit 75
  fi
}
if (( prio )); then
  trap 'unmark' EXIT
  trap 'unmark; exit 130' INT TERM HUP
  if [[ $host == auto:* || $host == local ]]; then touch $qtmp/plain-priority.$lane; marked+=(local); fi
  for h in $hosts; do
    (( ${marked[(Ie)$h]} )) && continue
    ssh -o ConnectTimeout=10 "$h" "touch \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null && marked+=($h)
  done
fi
local_held() { /bin/sh -c "$held_check"; (( $? != 0 )); }
# This Mac's one slot, nice'd, in the worktree itself. 75 = taken.
run_local() {
  [[ -n $src ]] || { echo "plain-remote: local needs a git worktree" >&2; exit 2; }
  local ran r
  ran=$(mktemp $qtmp/plain-remote-ran.XXXXXX) || exit 1
  rm -f $ran
  ( cd "$src" && /usr/bin/lockf -s -t 0 -k $qtmp/plain-local.lock /usr/bin/nice -n 10 /bin/sh -c "$inner" inner local "$src" "$lane" $queued "$cmd" $ran local ); r=$?
  # The command itself exited 75: pass it on, never run it again.
  if (( r == 75 )) && [[ -e $ran ]]; then rm -f $ran; exit 75; fi
  rm -f $ran
  return $r
}
# The test iPhone: one job at a time, in the worktree itself. 75 = taken.
if [[ $host == device || $host == duo ]]; then
  phonelock=$qtmp/plain-device.lock; phone=test; [[ $host == duo ]] && { phonelock=$qtmp/plain-duo.lock; phone=duo; }
  [[ -n $src ]] || { echo "plain-remote: device needs a git worktree" >&2; exit 2; }
  while true; do
    ran=$(mktemp $qtmp/plain-remote-ran.XXXXXX) || exit 1
    rm -f $ran
    ( cd "$src" && PLAIN_ON_DEVICE=1 PLAIN_PHONE=$phone /usr/bin/lockf -s -t 0 -k $phonelock /bin/sh -c "$inner" inner device "$src" "$lane" $queued "$cmd" $ran $host ); r=$?
    if (( r == 75 )) && [[ -e $ran ]]; then rm -f $ran; exit 75; fi
    rm -f $ran
    [[ $r -ne 75 ]] && exit $r
    give_up
    sleep $poll
  done
fi
if [[ $host == local ]]; then
  while true; do
    gone
    if (( prio )) || ! local_held; then
      run_local; r=$?
      [[ $r -ne 75 ]] && exit $r
    fi
    give_up
    sleep $poll
  done
fi
# auto: this Mac's one slot is tried on every round, not only the first (exit 75 = busy).
try_local() {
  [[ $host == auto:* ]] || return 0
  (( prio )) || ! local_held || return 0
  /usr/bin/lockf -s -t 0 -k $qtmp/plain-local.lock true || return 0
  unmark_others local
  gone
  run_local; local r=$?
  [[ $r -eq 75 ]] && { remark; return 0; }
  echo "plain-remote: ran on local" >&2; exit $r
}
synced=()
# Removes lanes whose .plain-lane mark is over 2 days old (no job since) and that hold no live
# lease (.leases/<lane>.<pid>, one per running job). Under the lock it checks again and moves the
# lane aside, so a sync that marked it in the meantime (under the same lock) keeps it; the slow
# delete runs after the lock. $1: the caller's own lane, never removed.
reap='cd "$HOME/plain-lanes" || exit 0
old=$(find . -mindepth 2 -maxdepth 2 -name .plain-lane -mmin +2880 2>/dev/null | cut -d/ -f2)
[ -n "$old" ] || exit 0
gone=$(/usr/bin/lockf -k -t 60 "${PLAIN_REMOTE_TMP:-/tmp}/plain-lanes-reap.lock" /bin/sh -c '\''for l in $2; do [ "$l" = "$1" ] && continue; [ -n "$(find "$l/.plain-lane" -mmin +2880 2>/dev/null)" ] || continue; live=0; for f in .leases/$l.*; do [ -e "$f" ] || continue; if kill -0 "${f##*.}" 2>/dev/null; then live=1; else rm -f "$f"; fi; done; [ $live = 0 ] || continue; mv "$l" ".reaped-$l-$$" && echo ".reaped-$l-$$"; done'\'' reap-lock "$1" "$old")
for d in $gone; do rm -rf "$d"; done'
# Sources only. build/ (Xcode), .build (SwiftPM), the generated project and the lane's own .git
# are excluded, and so kept on the host between jobs (rsync --delete leaves excluded files alone).
# .claude holds other worktrees (hundreds of MB); a lane synced before it was excluded loses its
# copy here. The lane's mark (.plain-lane) stays out of the snapshot, so the snapshot's tree is the
# worktree's commit tree (check.sh records a tier-2 pass by it). Lanes whose .plain-lane mark is over 2 days old (no job since) are removed.
sync_to() {
  local h=$1
  (( ${synced[(Ie)$h]} )) && return 0
  # Mark the lane as in use before anything else, under the reaper's lock: a lane is never removed
  # while a job is being synced into it.
  ssh "$h" "mkdir -p ~/plain-lanes/$lane && /usr/bin/lockf -k -t 60 \${PLAIN_REMOTE_TMP:-/tmp}/plain-lanes-reap.lock touch ~/plain-lanes/$lane/.plain-lane" || return 1
  rsync -az --delete --exclude build --exclude .build --exclude '*.xcodeproj' --exclude .git \
    --exclude 'scripts/local.env' --exclude /.claude --exclude .swiftpm --exclude DerivedData \
    --exclude node_modules --exclude .DS_Store --exclude /.plain-lane "$src/" "$h:plain-lanes/$lane/" || return 1
  [[ -n $main && -f $main/Config/Signing.local.xcconfig ]] && rsync -az $main/Config/Signing.local.xcconfig "$h:plain-lanes/$lane/Config/"
  ssh "$h" "cd ~/plain-lanes/$lane && rm -rf .claude && { [ -d .git ] || git init -q; grep -qx /.plain-lane .git/info/exclude 2>/dev/null || { mkdir -p .git/info; echo /.plain-lane >>.git/info/exclude; }; git rm -q --cached --ignore-unmatch .plain-lane >/dev/null 2>&1; git add -A >/dev/null 2>&1; git -c user.email=lane@local -c user.name=lane commit -qm snapshot >/dev/null 2>&1 || true; }
    /bin/sh -c ${(qq)reap} reap $lane; true"
  synced+=($h)
}
if (( sync )); then dir=plain-lanes/$lane; else dir=.; fi
# The slot check: the free slot's number, or "1+2" when both are free (PLAIN_REMOTE_SLOTS=2).
if (( slots == 2 )); then
  free_check='t=${PLAIN_REMOTE_TMP:-/tmp}; /usr/bin/lockf -s -t 0 -k "$t/plain-sim-1.lock" /usr/bin/lockf -s -t 0 -k "$t/plain-sim-2.lock" true && echo 1+2'
else
  free_check='t=${PLAIN_REMOTE_TMP:-/tmp}; for s in 1 2; do /usr/bin/lockf -s -t 0 -k "$t/plain-sim-$s.lock" true && { echo $s; break; }; done'
fi
# Poll every host's slots; run in the first free one (exit 75 = that slot was busy).
while true; do
  try_local
  for h in $hosts; do
    if (( ! prio )); then ssh -o ConnectTimeout=10 "$h" "/bin/sh -c ${(qq)held_check}" 2>/dev/null; [[ $? -eq 1 ]] && continue; fi
    free=$(ssh -o ConnectTimeout=10 "$h" "/bin/sh -c ${(qq)free_check}" 2>/dev/null)
    [[ -z $free ]] && continue
    if (( sync )); then sync_to $h || continue; fi
    unmark_others $h
    gone
    ran=plain-remote-ran.$lane.$queued.$$
    ssh "$h" "/bin/sh -c ${(qq)outer} outer ${(qq)inner} $slots $ran ${(qq)label[$h]} ${(qq)dir} ${(qq)lane} $queued ${(qq)cmd}"
    r=$?
    # 75: busy, or the command itself exited 75 (then it ran: pass it on, never run it again).
    if (( r == 75 )); then
      # Did the command run (and exit 75) or was the slot busy? Only a clear "busy" allows another
      # try; an answer that never comes ends the job (exit 1), so nothing ever runs twice.
      st=""
      for i in 1 2 3; do
        st=$(ssh -o ConnectTimeout=10 "$h" "f=\${PLAIN_REMOTE_TMP:-/tmp}/$ran; if [ -e \$f ]; then rm -f \$f; echo ran; else echo busy; fi" 2>/dev/null) && [[ -n $st ]] && break
        st=""; sleep 5
      done
      [[ $st == ran ]] && { echo "plain-remote: ran on ${label[$h]}" >&2; exit 75; }
      [[ $st == busy ]] || { echo "plain-remote: ${label[$h]}: lost contact after exit 75; the job may have run, not retrying" >&2; exit 1; }
    fi
    [[ $r -ne 75 ]] && { [[ ${#hosts} -gt 1 ]] && echo "plain-remote: ran on ${label[$h]}" >&2; exit $r; }
    remark
  done
  gone
  give_up
  sleep $poll
done
