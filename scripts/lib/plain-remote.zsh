#!/bin/zsh
# The shared job queue: run Plain builds and tests on a test Mac instead of the owner's Mac.
# This file is the source of truth; scripts/install-plain-remote.sh copies it to
# ~/.claude/scripts/plain-remote.zsh, the path every session calls (docs/development.md, "Test Macs").
#
# usage: plain-remote.zsh <host> <lane> '<command>'
#   host: mac1 | mac2 -> that test Mac only (use when the job needs files that live only there)
#         auto:<mac1|mac2> -> a slot on this Mac if free (not while the owner uses it), else the first free slot on
#                             <preferred>, then on the other test Macs (shared queue)
#         local -> wait for a slot on this Mac (in arrival order, polled every 20 s). With
#                  PLAIN_LOCAL_SLOTS=0 this Mac is closed: exit 75, nothing ran; auto: and fold pass it by
#         device -> the test iPhone: one job at a time on the phone (/tmp/plain-device.lock on the
#                   Mac that runs it), its id from the main checkout's scripts/local.env.
#                   PLAIN_PHONE_HOST there names the test Mac that reaches the phone: the job syncs to
#                   it, takes a build slot and the phone's lock, and runs in that Mac's desktop
#                   session (see desk). Not set (or empty in the environment): it runs in the worktree
#                   on this Mac, and takes no slot.
#         duo -> the owner's iPhone Duo wired to this Mac (owner, 2026-12-08): same as device,
#                always on this Mac, its own lock (/tmp/plain-duo.lock), PLAIN_PHONE=duo. Only
#                when the owner says it is free; Plain Dev only on it.
#         fold -> Device Hub fold/rotate jobs (the Duo's inner rows): this Mac's slots, or a test
#                 Mac named in PLAIN_FOLD_HOSTS, whichever frees first. None is named by default:
#                 on 2026-12-17 Device Hub could not be driven on either test Mac (-1712).
#         linux -> the Linux test box (x86sim; tests only): one simulator job at a time, and
#                  build jobs beside it (PLAIN_LINUX_SLOTS), run in the worktree here with PLAIN_ON_LINUX=1
#                  and PLAIN_LINUX_HOST (scripts/local.env); the command drives the box over ssh
#                  (scripts/linux-ui.sh). Opt-in by name: auto: never picks it. A box that does not
#                  answer (in Windows, off) sends the job to PLAIN_LINUX_FALLBACK (auto:mac1) at once.
#         actions -> a GitHub-hosted Mac (owner, 2026-12-23), in public: scripts/ci.sh, run here in the
#                    worktree, sends the commit it was queued with once a slot is held, so jobs line up here and
#                    never on GitHub. PLAIN_ACTIONS_SLOTS slots, one job per lane. Opt-in by name:
#                    auto: never picks it. Exit 75: nothing ran, use a test Mac.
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
# config, then runs <command> there under per-host slot locks: at most two jobs at a time per host
# (this Mac: /tmp/plain-local.lock, and /tmp/plain-local-2.lock with PLAIN_LOCAL_SLOTS=2, nice'd,
# in the worktree, one job per worktree at a time).
# Waiting jobs take whichever slot frees first (polled every 20 s), in arrival order (below).
# Bring results back with: rsync -az <ssh host>:plain-lanes/<lane>/<path> <local dest>
# Clean up when the lane's work is done (not after each job):
#   ssh <ssh host> 'rm -rf ~/plain-lanes/<lane>'  (simulators are the Mac's set, scripts/sim-set.sh; never delete them)
#   Lanes no job has used for 2 days are removed by the queue itself.
#
# Every job appends one line to the host's ~/plain-lanes/.queue.log (this Mac's slot:
# ~/Library/Logs/plain-queue.log), tab-separated:
#   lane host slot queued started ended wait_s run_s exit   (times: epoch seconds)
# and prints "plain-remote: <host> slot <n>: waited Xs, ran Ys, exit N" on stderr when it ends.
# <host> there is the alias (mac1, local, device), never a machine's name.
#
# Priority: PLAIN_PRIORITY=1 plain-remote.zsh ... marks this job as priority while it waits
#   (/tmp/plain-priority.<lane> on every host it may use, holding its ticket). Its ticket puts it
#   ahead of every other job (below). Queue copies from before 2026-12-10 skip a host with a mark
#   that is not theirs and is under 3 h old; this version does that only for their empty marks.
#   So a mark of this version is dated 2 minutes short of 3 h and written again every round: it
#   holds older copies off only while its job waits (and not while it syncs), however it ends.
#   The marks go as soon as the job starts (the one on its host from inside the slot), so a
#   running priority job never keeps other lanes off a host's other slot.
# A waiting job whose parent has gone (its lane ended) stops instead of running for nobody.
#
# Arrival order (2026-12-10): before its first try a job puts a ticket in /tmp/plain-queue on every
# host it may use (<class>.<queued>.<random>.<need>.<lane>; class 0 = priority; need s, b or w, see
# PLAIN_REMOTE_KIND) and refreshes it every round. It takes a slot on a host only when the jobs with
# live tickets ahead of it there, oldest first, each taking a free slot they can use, leave one it
# can use: so a job queued right after another ended waits behind the jobs already waiting, a
# priority job goes ahead of the rest (priority jobs in arrival order), and a both-slot job at the
# front keeps later jobs off the slots it waits for. A ticket not refreshed for 90 s is dead (its
# job was killed) and removed by the next job that looks. A job removes its tickets when it starts
# (the one on its host from inside the slot) or ends, on a signal too (SIGALRM from a caller's time
# limit: exit 142). The answer polled while waiting only says when to try; the one that decides is
# asked again from inside the slot, once it is held (inner): a job whose go is old, or that an
# older job lined up behind meanwhile, lets the slot go and waits again. The slot locks alone decide
# who runs, so tickets never make a job run twice. There is no lock around a line: a job stopped
# anywhere (suspended) holds nothing but its ticket, which runs out. Copies of the queue from before
# 2026-12-10 that are still waiting have no ticket and take any free slot, as they always did.
# Inside a slot the command's own 75 travels as 76 with a record (inner), so lockf's 75 always
# means "taken, nothing ran". After a try that ended 75, only the host's "slot taken" record
# (<ran>.busy) allows another try; with no record either way the job ends with 1 (it may have
# run), so nothing ever runs twice. A wait the caller cuts short (its alarm) stops a sync too.
#
# Options for scripts (environment; the command line above never changes):
#   PLAIN_REMOTE_SLOTS=2   take both of the host's slots at once, or neither (a test Mac
#                          only; scripts/perf-ab.sh measures this way). Never holds one slot
#                          while waiting for the other.
#   PLAIN_REMOTE_SYNC=0    don't sync the worktree; the command runs in the host's home folder.
#   PLAIN_REMOTE_WAIT=<s>  stop waiting for a slot after <s> seconds: exit 75, nothing ran.
#   PLAIN_REMOTE_TRY=1     one round of tries only (exit 75 at once when every slot is taken).
#   PLAIN_REMOTE_KIND=build  the job runs no simulator (builds, macOS package tests, lint): it may
#                          take a host's build-only slot (PLAIN_SIM_SLOTS, below), and on a host
#                          that has one it takes only that slot. Default sim: a job that does not
#                          say so may run a simulator and takes a simulator slot.
#   PLAIN_REMOTE_OUT=<dir>  device jobs: the folder here for the job's results (absolute, or under the
#                          worktree). The command writes to "$PLAIN_REMOTE_OUT": on a test Mac that is
#                          a folder there, brought back here however the job ends, its `verdict` file
#                          as soon as it is written.
# A job ends with its client (2026-12-15): while it runs, the client sends a heartbeat on the job's
# stdin (the ssh connection), and a watchdog beside the job on the host stops the job's whole
# process tree (its own process group, and every process started under it, by pid) when that
# stdin closes (the client or its ssh ended: TERM, INT, HUP, KILL, the connection closed) or stays
# silent for 10 minutes (PLAIN_REMOTE_GRACE). It sends TERM, then KILL 30 s later; the slot, lease,
# build note and log line go as for any job that ends. A short network loss does not stop a job:
# TCP holds the connection through it, and only 10 minutes of silence count, longer than any drop
# seen on the test Macs' network (seconds to a minute) and as long as the ssh client's own keepalive
# limit, so a client and its job give up on a dead connection at about the same time. The job's
# command reads no stdin (/dev/null). This Mac's slots work the same way.
# A job in a slot of a test Mac or of this Mac has a temp folder of its own, gone when it ends (inner,
# "own temp folder"): what its tests leave there never stays on the disk.
# Settings (the environment, else the main checkout's scripts/local.env):
#   PLAIN_ACTIONS_SLOTS=4  how many jobs run on GitHub's Macs at once, 1 to 4 (the account gets 5).
#   PLAIN_ACTIONS_DENY="lane ..."  lanes (or branches) that never go to GitHub, which is public; one
#                          with "private" in its name never does either.
#   PLAIN_SIM_SLOTS="mac2=1"  how many of a host's slots run simulator jobs (alias=1 or 2; local is
#                          this Mac). A host it does not name: all of them. With 1, the second slot
#                          runs build jobs only, build jobs run only there (never in the simulator
#                          slot, so no simulator job waits behind a build with a slot free), and a
#                          simulator job starts only while no other job runs there that is not a
#                          build job (one of an older queue copy too).
#   PLAIN_LOCAL_SIM=0      a simulator job with a choice of Macs (auto:*) never runs on this Mac.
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
    if [[ ! $pair =~ '^[A-Za-z0-9._-]+=[A-Za-z0-9._@-]+$' || ${pair%%=*} == (local|device|duo|fold|linux|actions|auto*) ]]; then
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
# This Mac's slots: 1, or 2 once PLAIN_LOCAL_SLOTS=2 is set (the environment, else the main
# checkout's scripts/local.env, one setting for every worktree). The second slot waits for that
# switch because two jobs at once here are only safe with per-slot simulator sets
# (scripts/lib/sim.zsh) and the Device Hub lock, and once no queue copy from before 2026-12-10 is
# still waiting or running here (those know one slot and no checkout lock): docs/development.md.
local_slots=${PLAIN_LOCAL_SLOTS:-}
[[ -z $local_slots && -n $main && -f $main/scripts/local.env ]] && local_slots=$(source $main/scripts/local.env >/dev/null 2>&1; print -r -- ${PLAIN_LOCAL_SLOTS:-})
local_slots=${local_slots:-1}
local_sim=${PLAIN_LOCAL_SIM:-}
[[ -z $local_sim && -n $main && -f $main/scripts/local.env ]] && local_sim=$(source $main/scripts/local.env >/dev/null 2>&1; print -r -- ${PLAIN_LOCAL_SIM:-})
[[ ${local_sim:=1} == (0|1) ]] || { echo "plain-remote: PLAIN_LOCAL_SIM is 0 or 1" >&2; exit 2; }
[[ $local_slots == (0|1|2) ]] || { echo "plain-remote: PLAIN_LOCAL_SLOTS is 0, 1 or 2" >&2; exit 2; }
# 0, in the environment or the main checkout's local.env, closes this Mac: the owner is using it. Asked
# every round, so a job that waits here when it closes never starts here; a running one goes on.
closed() {
  [[ ${PLAIN_LOCAL_SLOTS:-} == 0 ]] && return 0
  [[ -n $main && -f $main/scripts/local.env ]] && [[ $(unset PLAIN_LOCAL_SLOTS; source $main/scripts/local.env >/dev/null 2>&1; print -r -- ${PLAIN_LOCAL_SLOTS:-}) == 0 ]]
}
# How many of a host's slots may run a simulator job: PLAIN_SIM_SLOTS, alias=count pairs
# ("mac2=1"; local is this Mac), from the environment, else the main checkout's scripts/local.env.
# A host it does not name: every slot. With 1, the host's first slot runs simulator jobs and its
# second only build jobs (PLAIN_REMOTE_KIND=build): a 16 GB Mac swaps with two simulators.
sim_slots=${PLAIN_SIM_SLOTS-}
[[ -z ${PLAIN_SIM_SLOTS+x} && -n $main && -f $main/scripts/local.env ]] && sim_slots=$(source $main/scripts/local.env >/dev/null 2>&1; print -r -- ${PLAIN_SIM_SLOTS:-})
for pair in ${=sim_slots}; do
  [[ $pair =~ '^[A-Za-z0-9._-]+=[12]$' ]] || { echo "plain-remote: PLAIN_SIM_SLOTS takes alias=1 or alias=2 pairs, separated by spaces" >&2; exit 2; }
done
# $1 a host's alias (local for this Mac) -> its simulator slots.
sim_cap() {
  local pair all=2; [[ $1 == local ]] && all=$local_slots
  for pair in ${=sim_slots}; do [[ ${pair%%=*} == $1 ]] && { print $(( ${pair#*=} < all ? ${pair#*=} : all )); return; }; done
  print $all
}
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

if (( $# != 3 )); then sed -n '5,30p' ${0:A} | sed 's/^# \{0,1\}//' >&2; exit 2; fi
host=$1 lane=$2 cmd=$3
[[ $lane =~ '^[A-Za-z0-9._-]+$' ]] || { echo "plain-remote: the lane must be letters, digits, . _ -" >&2; exit 2; }
now=$EPOCHREALTIME queued=${now%.*}
# The arrival time in microseconds, for the ticket: jobs queued in the same second keep their order.
arrived=$queued${(r:6::0:)${${now#*.}[1,6]}}
slots=${PLAIN_REMOTE_SLOTS:-1} sync=${PLAIN_REMOTE_SYNC:-1}
wait_limit=${PLAIN_REMOTE_WAIT:-0} try_once=${PLAIN_REMOTE_TRY:-0} kind=${PLAIN_REMOTE_KIND:-sim}
[[ $slots == (1|2) && $wait_limit == <-> ]] || { echo "plain-remote: PLAIN_REMOTE_SLOTS is 1 or 2, PLAIN_REMOTE_WAIT seconds" >&2; exit 2; }
[[ $kind == (sim|build) ]] || { echo "plain-remote: PLAIN_REMOTE_KIND is sim or build" >&2; exit 2; }
# The phone jobs: the ids come from the main checkout's local.env, never a lane copy, and the
# "device" host can never reach the owner's Duo (a stale PLAIN_DEVICE put a lane job on it).
# phone_host: the test Mac that reaches the test iPhone (PLAIN_PHONE_HOST; the environment wins, empty
# too), or empty: the job runs here. hostlock: the lock such a job holds there beside its slot.
phone_host="" hostlock=""
if [[ $host == (device|duo) ]]; then
  [[ -n $src ]] || { echo "plain-remote: device needs a git worktree" >&2; exit 2; }
  phone_env=${PLAIN_REPO:-$HOME/plainbrowser}/scripts/local.env
  test_id=$(sed -n 's/^PLAIN_DEVICE=\([A-Za-z0-9-]*\).*/\1/p' $phone_env | head -1)
  duo_id=$(sed -n 's/^PLAIN_DUO_DEVICE=\([A-Za-z0-9-]*\).*/\1/p' $phone_env | head -1)
  if [[ $host == duo ]]; then export PLAIN_DEVICE=$duo_id; else export PLAIN_DEVICE=$test_id; fi
  if [[ -z $PLAIN_DEVICE || -z $duo_id ]]; then echo "plain-remote: $phone_env needs PLAIN_DEVICE and PLAIN_DUO_DEVICE" >&2; exit 2; fi
  if [[ $host == device && $PLAIN_DEVICE == $duo_id ]]; then echo "plain-remote: refused, the device host points at the owner's Duo" >&2; exit 2; fi
  if [[ $host == device ]]; then
    phone_host=${PLAIN_PHONE_HOST-$(source $phone_env >/dev/null 2>&1; print -r -- ${PLAIN_PHONE_HOST:-})}
    if [[ -n $phone_host ]]; then
      (( $(build_index "$phone_host") )) || { echo "plain-remote: PLAIN_PHONE_HOST is not a test Mac (${build_alias[*]})" >&2; exit 2; }
      kind=build hostlock=plain-device.lock
    fi
  fi
fi
# What the job needs on a host: s one slot that may run a simulator, b one slot of any kind (a
# build job: no simulator), w the whole host (both slots).
need=s; [[ $kind == build ]] && need=b; (( slots == 2 )) && need=w
if (( sync )) && [[ -z $src ]]; then echo "plain-remote: run it inside a git worktree" >&2; exit 2; fi

# hosts: the ssh hosts this job may use, in order; label: what logs and messages call each one
# (the alias; "remote" for an ssh host PLAIN_BUILD_HOSTS does not list, never its name).
# shown: what messages call the <host> argument. fold runs on this Mac's slot or a test Mac of
# PLAIN_FOLD_HOSTS (aliases whose Device Hub can be driven; the environment, else the main
# checkout's scripts/local.env), in that order.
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
    if [[ $pref == fold ]]; then
      fold_hosts=${PLAIN_FOLD_HOSTS-}
      [[ -z ${PLAIN_FOLD_HOSTS+x} && -n $main && -f $main/scripts/local.env ]] && fold_hosts=$(source $main/scripts/local.env >/dev/null 2>&1; print -r -- ${PLAIN_FOLD_HOSTS:-})
      for h in ${=fold_hosts}; do
        i=$(build_index "$h")
        (( i )) || { echo "plain-remote: PLAIN_FOLD_HOSTS names $h, not a test Mac (${build_alias[*]})" >&2; exit 2; }
        (( ${hosts[(Ie)${build_ssh[i]}]} )) || hosts+=(${build_ssh[i]})
      done
      (( ${#hosts} )) || echo "plain-remote: fold waits for this Mac's slot (no test Mac in PLAIN_FOLD_HOSTS)" >&2
    else
      i=$(build_index "$pref")
      (( i )) || { echo "plain-remote: that host is not a test Mac (${build_alias[*]})" >&2; exit 2; }
      hosts=(${build_ssh[i]})
      for h in $build_ssh; do (( ${hosts[(Ie)$h]} )) || hosts+=($h); done
    fi
  fi
elif [[ -n $phone_host ]]; then hosts=(${build_ssh[$(build_index "$phone_host")]})
elif [[ $host != (local|device|duo|linux|actions) ]]; then
  i=$(build_index "$host")
  if (( i )); then hosts=(${build_ssh[i]})
  elif (( ${#build_alias} )); then echo "plain-remote: that host is not a test Mac (${build_alias[*]}), local, device, duo, fold, linux, actions or auto:<test Mac>" >&2; exit 2
  else hosts=($host)  # no PLAIN_BUILD_HOSTS yet: an ssh host name, as before
  fi
fi
# cap: each test Mac's simulator slots (PLAIN_SIM_SLOTS).
typeset -A cap
for h in $hosts; do i=$(build_index "$h"); label[$h]=${${build_alias[i]:-}:-remote}; cap[$h]=$(sim_cap ${label[$h]}); done
case $host in
  local|device|duo|linux|actions) shown=$host ;;
  auto:fold) shown=fold ;;
  auto:*) shown=auto:${label[${hosts[1]}]} ;;
  *) shown=${label[${hosts[1]}]} ;;
esac
if (( slots == 2 )) && [[ $host == (local|device|duo|actions|auto:*) ]]; then
  echo "plain-remote: PLAIN_REMOTE_SLOTS=2 needs one test Mac or linux" >&2; exit 2
fi
prio=${PLAIN_PRIORITY:-0}
# ssh for the queue's own bookkeeping (marks, tickets, gates): a host that does
# not answer, a connection that stops answering, or a command that hangs there gives up within
# 30 s (perl's alarm: macOS has no timeout(1)) instead of holding the job.
sshq=(perl -e 'alarm shift; exec @ARGV' 30 ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
# The sync's own steps can take long on a loaded Mac (the reaper's lock, git add): no hard limit,
# only a dead connection ends them.
sshk=(ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=6)
# For the queue's own tests only (scripts/lib/plain-remote-test.zsh): the folder that holds the
# locks, marks and tickets (on a remote host, the same variable there; ssh never sends it, so the
# test Macs always use /tmp), the polling interval, and the age at which a ticket is dead.
qtmp=${PLAIN_REMOTE_TMP:-/tmp} poll=${PLAIN_REMOTE_POLL:-20} stale=${PLAIN_REMOTE_STALE:-90}
[[ $poll == <1-> && $stale == <1-> ]] || { echo "plain-remote: PLAIN_REMOTE_POLL and PLAIN_REMOTE_STALE are whole seconds" >&2; exit 2; }
# The heartbeat while a job runs, every $beat seconds, and the silence after which its watchdog
# stops it, and the time from its TERM to its KILL (see the top; the tests shorten all three).
beat=${PLAIN_REMOTE_BEAT:-5} grace=${PLAIN_REMOTE_GRACE:-600} kill_wait=${PLAIN_REMOTE_KILL:-30}
[[ $beat == <1-> && $grace == <1-> && $kill_wait == <1-> ]] || { echo "plain-remote: PLAIN_REMOTE_BEAT, PLAIN_REMOTE_GRACE and PLAIN_REMOTE_KILL are whole seconds" >&2; exit 2; }
# The heartbeat: a byte every $beat seconds while this client lives. When the client ends (even by
# KILL) it stops within $beat seconds and the pipe closes; a write after its reader went ends it.
# It runs while this client is its parent or its parent's parent (it is made in the process that
# becomes ssh, or the subshell around a local job): a client that ended (a zombie its caller has
# not reaped too) gives its children to launchd, and a pid used again is never their parent.
beats() { local me=$$ up; zmodload zsh/system; local mine=$sysparams[pid]
  while up=$(ps -o ppid= -p $mine 2>/dev/null | tr -d ' ') && [[ -n $up ]] &&
    [[ $up == $me || $(ps -o ppid= -p $up 2>/dev/null | tr -d ' ') == $me ]]; do print -n .; sleep $beat; done; }
# This job's place in line: a ticket (an empty file) in <tmp>/plain-queue (this Mac's own slots:
# <tmp>/plain-queue/local, a line of their own) on every host it may run on, named <class>.<arrival, epoch microseconds>.<random>.<slots>.<lane>. Class 0 is priority, 1 the rest;
# the first three fields, compared as numbers, order every waiter the same way on every host.
# The arrival time is this Mac's clock: every lane queues from this Mac, so one clock orders them.
ticket=$(( prio ? 0 : 1 )).$arrived.$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n').$need.$lane
[[ $ticket =~ '^[01]\.[0-9]+\.[0-9]+\.[sbw]\.' ]] || { echo "plain-remote: could not make a ticket" >&2; exit 1; }

# The gate, on one host (sh, the same on every Mac). A job that cannot run there now (another
# lane's priority mark, or, on this Mac, another job running in its checkout) removes its ticket
# there, so the jobs behind it never wait for it; it gets its ticket back, with its old place, as
# soon as it can run. Otherwise the gate refreshes the ticket (the heartbeat: it creates the ticket
# again if it is gone), removes tickets nobody refreshed for $3 seconds (their job is dead), and
# prints:
#   held  another lane's priority mark (under 3 h old) is there and this job is not priority
#   busy  another job runs in this job's checkout ($4; for actions, in its lane; for a phone job, on
#         the phone)
#   go    this job gets a free slot when the jobs with live tickets ahead of it, oldest first, each
#         take a free slot they can use (a simulator job one of the first $5 slots, a build job any
#         or, on a host with a cap ($5 under its slots), only a build-only one); a whole-host job
#         ahead takes every slot or, when not all are free, keeps them all (so later jobs never
#         starve it)
#   wait  otherwise
# $1 this job's ticket, $2 local1 or local2 (this Mac's one or two slots), actions<n> (the n slots for
# GitHub's Macs, on this Mac) or sim (a test Mac's two),
# $3 dead after seconds, $4 a lock the job holds beside its slot (this Mac: the checkout's; a phone job
# on a test Mac: the phone's, a name in that Mac's tmp folder), $5 the host's simulator slots.
# $6 empty: the question asked while waiting. s, b or w: asked by inner from inside the slot it holds
# (s a simulator slot, b a build-only one, w both), the answer that decides: the same rule, with
# that slot counted as free and as this job's. A go is so never used after the line changed: a job
# that got go and was held up, or an older job that lined up again meanwhile, is seen there.
# $7 with $6: the lock of the slot it holds. On a host with a cap ($5 under its slots), a simulator
# job also needs the cap not used up by the jobs running there (a job that says it is a build job,
# <lock>.build, does not use it; any other does, a queue copy's from before 2026-12-10 too).
# Tickets are read before the slots: a job that takes a slot in between is counted twice (as a
# ticket and as a taken slot), never not at all; when that makes the answer wait, the gate reads
# the line again at once instead of leaving the slot idle for a round.
# No lock is needed around it: a gate that removes as dead a ticket refreshed in the same moment
# (its job was held up for $3 seconds) only costs that job one round, as its next gate puts the
# ticket back under the same name. PLAIN_REMOTE_GATE_HOOK is for the queue's tests only.
gate='t=${PLAIN_REMOTE_TMP:-/tmp} me=$1 pool=$2 stale=$3 colock=${4:-} cap=${5:-2} hk=${6:-} own=${7:-}; q=$t/plain-queue
case $pool in local*) q=$q/local ;; actions*) q=$q/actions ;; esac
case $colock in ""|/*) ;; *) colock=$t/$colock ;; esac
num() { case $1 in ""|*[!0-9]*) return 1 ;; esac; }
# Sets p, w (queued), u (random), n (need), l (lane) from a ticket name; false for any other file.
parse() { p=${1%%.*}; r=${1#*.}; w=${r%%.*}; r=${r#*.}; u=${r%%.*}; r=${r#*.}; n=${r%%.*}; l=${r#*.}
  num "$p" && num "$w" && num "$u" && case $n in s|b|w) ;; *) return 1 ;; esac && [ "$l" != "$r" ] && [ -n "$l" ]; }
parse "$me" || exit 1
mp=$p mw=$w mu=$u mn=$n lane=$l
# True when the ticket just parsed is ahead of this one.
earlier() { [ "$p" -lt "$mp" ] || { [ "$p" -eq "$mp" ] && { [ "$w" -lt "$mw" ] || { [ "$w" -eq "$mw" ] && [ "$u" -lt "$mu" ]; }; }; }; }
num "$cap" || exit 1
now=$(date +%s)
# Debris of jobs killed outright: marks of this version (with a ticket) nobody wrote again for
# 5 minutes (written 178 minutes old, so over 183), and job records of this version over a day old
# (each is read seconds after it is made; plain-queue-rec.*, never the plain-remote-ran.* records
# that queue copies from before 2026-12-10 make as a job starts).
find "$t" -maxdepth 1 -name "plain-priority.*" -size +0 -mmin +183 -exec rm -f {} + 2>/dev/null
find "$t" -maxdepth 1 -name "plain-queue-rec.*" -mmin +1440 -exec rm -f {} + 2>/dev/null
# Also the staging file of a mark, left by a shell killed before its rename (written 178 minutes old, so
# over 183 only once 5 minutes stale), and checkout-line tickets a day old (a checkout never used
# again; this Mac only).
find "$t" -maxdepth 1 -name ".plain-priority.*" -mmin +183 -exec rm -f {} + 2>/dev/null
[ -n "$colock" ] && find "$t" -maxdepth 2 -path "$t/plain-local-co.*.lock.line/*" -mmin +1440 -exec rm -f {} + 2>/dev/null
# A priority job writes its mark here every round while it waits (mark_sh, the same, inline).
if [ -z "$hk" ] && [ "$mp" = 0 ]; then
  echo "$me" >"$t/.plain-priority.$lane.$$" && touch -t "$(date -r $((now - 10680)) +%Y%m%d%H%M.%S)" "$t/.plain-priority.$lane.$$" &&
    mv -f "$t/.plain-priority.$lane.$$" "$t/plain-priority.$lane"
  rm -f "$t/.plain-priority.$lane.$$"
fi
if [ "$mp" != 0 ]; then
  for f in "$t"/plain-priority.*; do
    [ -e "$f" ] || continue; [ "$f" = "$t/plain-priority.$lane" ] && continue
    # A mark with a ticket in it is from this version: its job is in line by its ticket (class 0),
    # and a dead one stops counting when its ticket runs out. Only empty marks (queue copies from
    # before 2026-12-10, which have no ticket) still hold the host.
    [ -s "$f" ] && continue
    [ -n "$(find "$f" -mmin -180 2>/dev/null)" ] && { [ -n "$hk" ] || rm -f "$q/$me"; echo held; exit 0; }
  done
fi
# This Mac: the jobs of one checkout also keep a line of their own (<checkout lock>.line, the same
# tickets), so a job that waits for its checkout keeps its place there while it is out of the
# host line: the next job of that checkout (a chained one) never goes before it.
if [ -n "$colock" ]; then
  [ -n "$hk" ] || { mkdir -p "$colock.line" 2>/dev/null; touch "$colock.line/$me"; }
  older=0
  for f in "$colock.line"/*; do
    [ -e "$f" ] || continue
    b=${f##*/}; [ "$b" = "$me" ] && continue
    parse "$b" || continue
    m=$(stat -f %m "$f" 2>/dev/null) || continue
    if [ $((now - m)) -gt "$stale" ]; then rm -f "$f"; continue; fi
    earlier && older=1
  done
  # From inside the slot (the checkout lock held): an older job of the checkout goes first.
  [ -n "$hk" ] && [ $older = 1 ] && { echo wait; exit 0; }
  if [ -z "$hk" ] && { [ $older = 1 ] || ! /usr/bin/lockf -s -t 0 -k "$colock" true; }; then rm -f "$q/$me"; echo busy; exit 0; fi
fi
if [ -z "$hk" ]; then
  mkdir -p "$q" 2>/dev/null; [ -e "$q/.used.$me" ] || touch "$q/$me" || exit 1
fi
find "$q" -maxdepth 1 -name ".used.*" -mmin +1440 -exec rm -f {} + 2>/dev/null
case $pool in
  local1) set -- "$t/plain-local.lock" ;;
  local2) set -- "$t/plain-local.lock" "$t/plain-local-2.lock" ;;
  actions*) set --; while [ $# -lt "${pool#actions}" ]; do set -- "$@" "$t/plain-actions-$(($# + 1)).lock"; done ;;
  *) set -- "$t/plain-sim-1.lock" "$t/plain-sim-2.lock" ;;
esac
all=$#; [ "$cap" -gt "$all" ] && cap=$all
# The live tickets ahead of this one, oldest first, one "class queued random need" line each.
line() {
  for f in "$q"/*; do
    [ -e "$f" ] || continue
    b=${f##*/}; [ "$b" = "$me" ] && continue
    parse "$b" || continue
    m=$(stat -f %m "$f" 2>/dev/null) || continue
    if [ $((now - m)) -gt "$stale" ]; then rm -f "$f"; continue; fi
    earlier && echo "$p $w $u $n"
  done | sort -n -k1,1 -k2,2 -k3,3
}
v=wait
for try in 1 2 3; do
  ahead=$(line)
  [ -n "${PLAIN_REMOTE_GATE_HOOK:-}" ] && /bin/sh -c "$PLAIN_REMOTE_GATE_HOOK" hook "$try$hk" "$me" </dev/null >/dev/null 2>&1
  # Free slots: fs of the first $cap (simulator slots), fb of the rest (build-only). sims: the
  # simulator jobs the host may still start (its cap less those running), when it has a cap. A taken
  # slot holds a simulator job unless a live build job of this version says otherwise (<lock>.build,
  # its pid and that process start time, so a pid used again says nothing): queue copies from
  # before 2026-12-10 say no kind, so their jobs count as simulators.
  fs=0 fb=0 i=0 sims=$all
  for k; do
    i=$((i + 1))
    if /usr/bin/lockf -s -t 0 -k "$k" true; then if [ $i -le "$cap" ]; then fs=$((fs + 1)); else fb=$((fb + 1)); fi; continue; fi
    [ "$cap" -lt "$all" ] || continue
    [ "$k" = "$own" ] && continue
    bp="" bs=""; { read -r bp bs <"$k.build"; } 2>/dev/null
    num "$bp" && [ -n "$bs" ] && [ "$(echo $(ps -o lstart= -p "$bp" 2>/dev/null))" = "$bs" ] && continue
    sims=$((sims - 1))
  done
  [ "$cap" -lt "$all" ] && sims=$((cap - (all - sims)))
  case $hk in s) fs=$((fs + 1)) ;; b) fb=$((fb + 1)) ;; w) fs=$cap fb=$((all - cap)) sims=$cap ;; esac
  for n in $(echo "$ahead" | cut -d" " -f4); do
    case $n in
      s) [ $fs -gt 0 ] && [ $sims -gt 0 ] && fs=$((fs - 1)) sims=$((sims - 1)) ;;
      b) if [ $fb -gt 0 ]; then fb=$((fb - 1)); elif [ $fs -gt 0 ] && [ "$cap" -ge "$all" ]; then fs=$((fs - 1)); fi ;;
      w) fs=0 fb=0 ;;
    esac
  done
  # This job: on the slot it holds ($6), else on any it may use; a simulator job needs one of sims.
  case ${hk:-$mn} in
    s) [ $fs -gt 0 ] && { [ "$mn" != s ] || [ $sims -gt 0 ]; } && { [ "$mn" != b ] || [ "$cap" -ge "$all" ]; } && v=go ;;
    b) if [ -n "$hk" ] || [ "$cap" -lt "$all" ]; then [ $fb -gt 0 ] && v=go; else [ $((fs + fb)) -gt 0 ] && v=go; fi ;;
    w) [ $fs -eq "$cap" ] && [ $fb -eq $((all - cap)) ] && v=go ;;
  esac
  [ $v = go ] && break
  [ "$(line)" = "$ahead" ] && break
done
[ $v = go ] && [ -z "$hk" ] && [ -n "${PLAIN_REMOTE_GATE_HOOK:-}" ] && /bin/sh -c "$PLAIN_REMOTE_GATE_HOOK" hook go "$me" </dev/null >/dev/null 2>&1
echo $v'
# Writes this job's priority mark on a host: its ticket inside, and its time set 2 minutes short of
# the 3 hours for which queue copies from before 2026-12-10 honor a mark. The job's gate writes it
# again every round, so they stay off the host while the job waits, and are free again at most
# 2 minutes after it stops (started, withdrew, or was killed with no chance to clean up).
# Made aside and renamed into place, so no mark is ever seen fresh, empty or half written.
# $1 lane, $2 ticket.
mark_sh='f=${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$1 n=${PLAIN_REMOTE_TMP:-/tmp}/.plain-priority.$1.$$
echo "$2" >"$n" && touch -t "$(date -r $(( $(date +%s) - 10680 )) +%Y%m%d%H%M.%S)" "$n" && mv -f "$n" "$f"; r=$?
rm -f "$n"; exit $r'
# Puts this job's ticket ($1) in a host's line ($2: "" for the test Mac slots, /local for its own),
# unless the job has started there (.used.<ticket>, made by inner): a put that arrives late (its
# ssh was slow) never brings back the ticket of a job that is running or done.
put_sh='q=${PLAIN_REMOTE_TMP:-/tmp}/plain-queue$2; mkdir -p "$q" && { [ -e "$q/.used.$1" ] || touch "$q/$1"; }'

# The watchdog (perl, beside a running job; inner starts it): $1 the job's pid, also its process
# group, $2 the grace. It reads the heartbeat on stdin and ends when the job and its group are gone.
# When stdin closes or is silent for the grace, it stops the job: TERM to the group and to every
# process under the job (some leave the group; each known by pid and start time, from ps before the
# TERM), then KILL to those left after 30 s (plain_kill). It never stops anything else. A process that left the
# job's tree before that look (its parent ended first) and its group is not found.
dog='use strict; $SIG{PIPE} = "IGNORE"; my ($job, $grace) = @ARGV; my $last = time; my $why = "";
# The job is there until its process and its group are both gone (it makes its group just after it
# starts, maybe after this looks).
while (kill(0, -$job) || kill(0, $job)) {
  my $rin = ""; vec($rin, 0, 1) = 1;
  if (select(my $r = $rin, undef, undef, 1) > 0) {
    my $k = sysread(STDIN, my $b, 4096);
    if (!$k) { $why = "its client is gone"; last }
    $last = time; next;
  }
  if (time - $last >= $grace) { $why = "no word from its client for ${grace}s"; last }
}
exit 0 unless $why;
# Stopping: inner, whose job may end at the TERM, waits for this to finish instead of ending it.
$SIG{TERM} = "IGNORE";
# Every process under the job, with its start time: a pid used again is never signalled.
sub procs { my %p; for (`ps -A -o pid=,ppid=,lstart=`) { my ($pid, $pp, $st) = /^\s*(\d+)\s+(\d+)\s+(.*?)\s*$/ or next; $p{$pid} = [$pp, $st] } return %p }
my %p = procs(); my %kids; for (keys %p) { push @{$kids{$p{$_}[0]}}, $_ }
my @t = ($job); for (my $i = 0; $i < @t; $i++) { push @t, @{$kids{$t[$i]} || []} }
my %st = map { $_ => ($p{$_} ? $p{$_}[1] : "") } @t;
sub left { my %n = procs(); return grep { $n{$_} && $n{$_}[1] eq $st{$_} } @t }
print STDERR "plain-remote: $why; stopping its job\n";
kill "TERM", -$job; kill "TERM", left();
for (1 .. ($ENV{plain_kill} || 30)) { last unless kill(0, -$job) || left(); sleep 1 }
kill "KILL", -$job; kill "KILL", left();
exit 1'

# desk (zsh, on a test Mac, in place of the job's login shell): runs the command $1 in the Mac's
# desktop session, because an ssh session has no unlocked login keychain and codesign fails in it. A
# one-off LaunchAgent with a name of its own, its files in a folder of its own in the tmp folder, never
# in ~/Library/LaunchAgents. Shows the output as it comes (stdout and stderr together) and exits with
# the command's status. $2 the watchdog's code, $3 the agent's, $4 the seconds from TERM to KILL.
# The agent lives on the byte it gets here every second (the hb pipe): when this process ends, even by
# KILL, the agent stops its command and removes itself and the folder. It has half of $4 for that, so
# that a TERM here is done before the job's own watchdog sends the KILL.
desk='zmodload zsh/system zsh/parameter || exit 1
cmd=$1 dog=$2 agent=$3 kw=$4 me=gui/$UID half=$(( $4 > 1 ? $4 / 2 : 1 ))
trap "" PIPE
launchctl print $me >/dev/null 2>&1 || { echo "plain-remote: no desktop session on this Mac: someone must be logged in there" >&2; exit 1; }
d=$(mktemp -d ${PLAIN_REMOTE_TMP:-/tmp}/plain-desk.XXXXXX) || exit 1
name=plain.desk.${d##*.}
drain() { while sysread -i $o -o 1; do :; done; }
finish() {
  trap "" HUP INT TERM
  launchctl bootout $me/$name >/dev/null 2>&1
  local n=0
  while launchctl print $me/$name >/dev/null 2>&1 && (( n++ < 25 )); do sleep 0.2; done
  rm -rf -- $d
}
alive() { [[ -s $d/pid ]] && kill -0 $(<$d/pid) 2>/dev/null; }
stop() {
  trap "" HUP INT TERM
  exec {hb}>&-
  local n=0
  # The agent needs $half and, on a busy Mac, many seconds of ps more. Booted out before its KILL it
  # leaves what ignores TERM. A KILL here leaves it to sweep.
  while [[ ! -e $d/rc ]] && alive && (( n++ < kw * 15 )); do sleep 0.2; done
  drain; finish; exit $1
}
mkfifo $d/hb && : >$d/out && sysopen -rw -o cloexec -u hb $d/hb && sysopen -r -o cloexec -u o $d/out || { rm -rf -- $d; exit 1; }
trap "stop 129" HUP; trap "stop 130" INT; trap "stop 143" TERM
print $$ >$d/desk; print -r -- $cmd >$d/cmd; print -r -- $dog >$d/dog; print -r -- $agent >$d/agent
{ for v in ${(k)parameters[(R)*export*]}; do [[ $v == (PLAIN_*|LANG|LC_*|HOME) ]] && print -r -- "export $v=${(qq)${(P)v}}"; done
  print -r -- "cd -- ${(qq)PWD}"; } >$d/env
print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict><key>Label</key><string>$name</string><key>ProgramArguments</key><array>
<string>/bin/zsh</string><string>-f</string><string>$d/agent</string><string>$d</string><string>$name</string><string>$half</string>
</array><key>RunAtLoad</key><true/><key>ProcessType</key><string>Interactive</string></dict></plist>" >$d/job.plist
launchctl bootstrap $me $d/job.plist || { echo "plain-remote: the desktop session did not take the job" >&2; finish; exit 1; }
began=$SECONDS beat=-1
while true; do
  # rc is looked at before the output is read, so nothing written before it is lost.
  over=0; [[ -e $d/rc ]] && over=1
  drain
  (( over )) && break
  (( SECONDS != beat )) && { print -nu $hb .; beat=$SECONDS; }
  if ! alive && [[ ! -e $d/rc ]] && { [[ -s $d/pid ]] || (( SECONDS - began > 60 )); }; then
    echo "plain-remote: the job in the desktop session $([[ -s $d/pid ]] && echo ended without a result || echo did not start)" >&2
    # Its command may live on: stopped as the watchdog stops one whose client is gone.
    [[ -s $d/job ]] && plain_kill=$half perl $d/dog $(<$d/job) 1 </dev/null 2>/dev/null
    finish; exit 1
  fi
  sleep 0.2
done
r=$(<$d/rc)
finish
exit $r'
# The agent itself (zsh, started by launchd): $1 its folder, $2 its name, $3 the seconds from TERM to
# KILL. The command runs in a process group of its own beside the same watchdog as every job.
desk_agent='zmodload zsh/system
d=$1 name=$2 half=$3 jp=""
exec </dev/null >>$d/out 2>&1
end_group() {
  [[ -n $jp ]] || return 0
  kill -TERM -- -$jp 2>/dev/null || return 0
  local n=0
  while kill -0 -- -$jp 2>/dev/null && (( n++ < half * 5 )); do sleep 0.2; done
  kill -KILL -- -$jp 2>/dev/null
}
gone() { rm -rf -- $d; trap - TERM; launchctl bootout gui/$UID/$name; exit 1; }
trap "[[ -n \$jp ]] && plain_kill=$half perl $d/dog \$jp 1 </dev/null 2>/dev/null; exit 143" TERM
sysopen -r -o nonblock,cloexec -u hb $d/hb || exit 1
print $$ >$d/pid
# Nothing starts before the first byte: desk may have ended meanwhile.
sysread -t 60 -i $hb x || gone
source $d/env
perl -e "setpgrp(0, 0); exec @ARGV or exit 127" zsh -lc "$(<$d/cmd)" & jp=$!
print $jp >$d/job
plain_kill=$half perl $d/dog $jp 120 <&$hb 2>/dev/null & dp=$!
wait $jp; r=$?
# A watchdog that is stopping the command ignores this and finishes first.
kill $dp 2>/dev/null; wait $dp 2>/dev/null
end_group
print $r >$d/rc.new && mv $d/rc.new $d/rc
# desk reads rc and boots this agent out. The pipe closes instead when desk is gone: clean up here.
while sysread -t 120 -i $hb x; do :; done
gone'

# Runs inside a slot (sh, the same on every Mac): drops this lane's priority mark on the host,
# runs the command in a login shell (for Homebrew's PATH), then logs the job.
# It never exits 75 itself, so a 75 from lockf around it always means "slot taken, nothing ran":
# when the command exits 75 it creates <$6>.rc and exits 76 (a command's own 76 comes with no .rc).
# Without the .rc (lost) a 75 reads as 76: a wrong status at worst, never a second run.
# $1 slot, $2 folder (absolute, or under $HOME), $3 lane, $4 queued epoch, $5 command, $6 the
# job's record path (see above),
# $7 the host's alias for the log and the last line (never the machine's own name), $8 the job's
# ticket on this host (removed as the job starts), when it has one.
inner='slot=$1 dir=$2 lane=$3 queued=$4 cmd=$5 ran=$6 label=${7:-host} ticket=${8:-}
case $slot in local|local-2) pool=/local ;; actions-*) pool=/actions ;; *) pool="" ;; esac
# here: the job runs on this Mac, not on a test Mac.
case $slot in local|local-2|device|linux|linux-*|actions-*) here=1 ;; *) here="" ;; esac
# The go of the gate came from before this slot was held; the answer that decides is asked now,
# from inside the slot (the gate in the environment, plain_gate, with plain_pool and plain_cap):
# when an older job needs this slot now, nothing runs (<$6>.stale, exit 77) and the job asks again.
t=${PLAIN_REMOTE_TMP:-/tmp}
case $slot in local) own=$t/plain-local.lock ;; local-2) own=$t/plain-local-2.lock ;; 1|2) own=$t/plain-sim-$slot.lock ;; actions-*) own=$t/plain-$slot.lock ;; *) own="" ;; esac
if [ -n "$ticket" ] && [ -n "${plain_gate:-}" ]; then
  case $slot in 1+2) hk=w ;; local) hk=1 ;; local-2) hk=2 ;; actions-*) hk=${slot#actions-} ;; *) hk=$slot ;; esac
  [ "$hk" = w ] || { if [ "$hk" -gt "${plain_cap:-2}" ]; then hk=b; else hk=s; fi; }
  v=$(/bin/sh -c "$plain_gate" gate "$ticket" "${plain_pool:-sim}" "${stale:-90}" "${plain_colock:-}" "${plain_cap:-2}" "$hk" "$own")
  [ "$v" = go ] || { touch "$ran.stale"; exit 77; }
fi
# A build job says so beside its slot lock while it runs (<lock>.build, this pid), so a host with a
# simulator cap does not count it as a simulator (see the gate).
build=""
if [ "${plain_kind:-}" = build ] && [ -n "$own" ]; then
  echo $$ $(ps -o lstart= -p $$) >"$own.build.$$" && mv -f "$own.build.$$" "$own.build" && build=$own.build
  rm -f "$own.build.$$"
fi
# With a watchdog (plain_watch, the grace, and plain_dog, its code; a queue copy from before
# 2026-12-15 sends neither): the command runs in a process group of its own, the watchdog beside it.
watch=${plain_watch:-} dog=${plain_dog:-} kill_wait=${plain_kill:-30} desk=${plain_desk:-} agent=${plain_agent:-}
# A phone job on a test Mac holds the phone now: its place in the phone line goes.
case ${plain_colock:-} in ""|/*) ;; *) rm -f "$t/$plain_colock.line/$ticket" ;; esac
unset plain_gate plain_pool plain_cap plain_kind plain_colock plain_watch plain_dog plain_kill plain_desk plain_agent
rm -f "${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null
[ -n "$ticket" ] && touch "${PLAIN_REMOTE_TMP:-/tmp}/plain-queue$pool/.used.$ticket" 2>/dev/null
[ -n "$ticket" ] && rm -f "${PLAIN_REMOTE_TMP:-/tmp}/plain-queue$pool/$ticket" 2>/dev/null
case $dir in /*) ;; *) dir=$HOME/$dir ;; esac
if [ -n "$here" ]; then log=$HOME/Library/Logs/plain-queue.log; else log=$HOME/plain-lanes/.queue.log; fi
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
# What a phone job left in the desktop session (its desk killed outright): its agent gets the time to
# stop its command, then agent and files go, before the phone and the slot are free. Only the job
# that holds the phone calls it, so every such folder is its own or a dead job of before it.
sweep() {
  [ -n "$desk" ] || return 0
  for f in "$t"/plain-desk.*; do
    n=0
    while [ -s "$f/pid" ] && kill -0 "$(cat "$f/pid" 2>/dev/null)" 2>/dev/null && [ $n -lt "$kill_wait" ]; do sleep 1; n=$((n + 1)); done
    [ -d "$f" ] || continue
    launchctl bootout "gui/$(id -u)/plain.desk.${f##*.}" 2>/dev/null
    rm -rf "$f"
  done
}
# The own temp folder of a job in a slot of a Mac, pjob<pid of this shell> in the user temp folder:
# TMPDIR and, for Foundation, which asks the system, the suffix the system puts behind the user temp
# and cache folders (Apple documents it nowhere; without it tests write where they did before). A
# phone job has none: its command is not under this shell. docs/development.md, "Test Macs".
# A note beside the folder, pjob<pid>.job ("plain-job <process group of the command, - before it runs>"),
# says it is ours: without one nothing is ever removed. Its folders go before it does.
# $1 the number. Tests leave folders they made read-only.
note() {
  w="" g=""
  [ -f "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] && { read -r w g <"$1"; } 2>/dev/null
  [ "$w" = plain-job ] && case $g in -) ;; ""|*[!0-9]*) return 1 ;; esac
}
# Whole or not at all: on a full disk the note before it stays.
put_note() { echo "plain-job $1" >"$tb/pjob$$.new" && mv -f "$tb/pjob$$.new" "$tb/pjob$$.job" && return 0; rm -f "$tb/pjob$$.new"; return 1; }
drop_tmp() {
  case $1 in ""|*[!0-9]*) return 1 ;; esac
  note "$tb/pjob$1.job" || return 1
  for f in "$cb/pjob$1" "$tb/pjob$1"; do
    [ -d "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || continue
    rm -rf "$f" 2>/dev/null
    [ -e "$f" ] && { chmod -R u+rwx "$f" 2>/dev/null; sleep 1; rm -rf "$f" 2>/dev/null; }
    [ ! -e "$f" ] || return 1
  done
  rm -f "$tb/pjob$1.job"
}
mytmp="" tb="" cb="" pg=""
make_tmp() {
  case $slot in 1|2|1+2|local|local-2) ;; *) return 0 ;; esac
  [ -z "$desk" ] || return 0
  if [ -n "${PLAIN_REMOTE_TMP:-}" ]; then tb=$t/T cb=$t/C; mkdir -p "$tb" "$cb"
  else tb=$(getconf DARWIN_USER_TEMP_DIR) cb=$(getconf DARWIN_USER_CACHE_DIR); tb=${tb%/} cb=${cb%/}; fi
  case $tb in /*/T) ;; *) return 0 ;; esac
  case $cb in /*/C) ;; *) return 0 ;; esac
  # Those of jobs killed with everything around them: their shell and their command are gone (one
  # with no command noted yet: 10 minutes old).
  for m in "$tb"/pjob*.job; do
    note "$m" || continue
    n=${m##*/pjob}; n=${n%.job}
    [ "$n" != $$ ] && kill -0 "$n" 2>/dev/null && continue
    if [ "$g" != - ]; then kill -0 -"$g" 2>/dev/null && continue
    elif [ "$n" != $$ ] && [ -z "$(find "$m" -mmin +10 2>/dev/null)" ]; then continue; fi
    drop_tmp "$n"
  done
  # A folder or file of that name still there is not ours to use.
  # Made here, always before anything asks for it: one the system makes itself can never be deleted.
  if [ ! -e "$tb/pjob$$.job" ] && [ ! -e "$tb/pjob$$" ] && [ ! -e "$cb/pjob$$" ] && mkdir -m 700 "$tb/pjob$$" && { put_note - || { rmdir "$tb/pjob$$"; false; }; }; then
    mytmp=pjob$$
    export TMPDIR="$tb/$mytmp/" DIRHELPER_USER_DIR_SUFFIX=$mytmp
  else echo "plain-remote: no temp folder of its own for this job" >&2; fi
}
end_tmp() {
  [ -n "$mytmp" ] || return 0
  # A job stopped by a signal here may still be ending: its group first, as long as the watchdog gives it.
  n=0; while [ -n "$pg" ] && kill -0 -"$pg" 2>/dev/null && [ $n -lt "$kill_wait" ]; do sleep 1; n=$((n + 1)); done
  drop_tmp $$ || echo "plain-remote: the temp folder of this job did not go whole; a later job removes it" >&2
  mytmp=""
}
done_job() {
  sweep
  end_tmp
  # The results are whole: the client may fetch them and remove the folder.
  [ -n "$desk" ] && [ -d "${PLAIN_REMOTE_OUT:-}" ] && : >"$PLAIN_REMOTE_OUT/.done"
  release
  [ -n "$build" ] && { read -r bp bs <"$build"; } 2>/dev/null && [ "$bp" = $$ ] && rm -f "$build"
  end=$(date +%s); h=$label
  mkdir -p "${log%/*}" 2>/dev/null
  printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$lane" "$h" "$slot" "$queued" "$start" "$end" $((start - queued)) $((end - start)) "$1" >>"$log" 2>/dev/null
  echo "plain-remote: $h slot $slot: waited $((start - queued))s, ran $((end - start))s, exit $1" >&2
}
jp="" dp=""
# A job in the desktop session is waited for: its agent ends before the phone and the slot are free.
stop_job() { pg=$jp; [ -n "$dp" ] && kill "$dp" 2>/dev/null; [ -n "$jp" ] && kill -TERM -"$jp" 2>/dev/null; [ -n "$desk" ] && [ -n "$jp" ] && wait "$jp" 2>/dev/null; jp="" dp=""; }
trap "stop_job; done_job 129; exit 129" HUP
trap "stop_job; done_job 130; exit 130" INT
trap "stop_job; done_job 143; exit 143" TERM
if [ -z "$here" ]; then
  mkdir -p "$HOME/plain-lanes/.leases"
  lease=$HOME/plain-lanes/.leases/$lane.$$
  reaplock '\'': >"$1"; [ -f "$2/.plain-lane" ] && touch "$2/.plain-lane"; true'\'' || { lease=""; echo "plain-remote: no lease" >&2; exit 1; }
fi
cd "$dir" || { echo "plain-remote: no folder $dir" >&2; done_job 1; exit 1; }
sweep
make_tmp
# The folder for a phone job'\''s results; one nobody brought home goes after a day.
if [ -n "$desk" ] && [ -n "${PLAIN_REMOTE_OUT:-}" ]; then
  mkdir -p "$PLAIN_REMOTE_OUT"
  find "$HOME/plain-lanes/$lane/build/device-out" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} + 2>/dev/null
fi
if [ -n "$watch" ] && [ -n "$dog" ]; then
  set -- zsh -lc "$cmd"
  [ -n "$desk" ] && set -- /bin/zsh -fc "$desk" desk "$cmd" "$dog" "$agent" "$kill_wait"
  exec 3<&0
  perl -e "setpgrp(0, 0); exec @ARGV or exit 127" "$@" </dev/null 3<&- & jp=$!
  [ -n "$mytmp" ] && put_note "$jp"
  plain_kill=$kill_wait perl -e "$dog" "$jp" "$watch" <&3 3<&- & dp=$!
  exec 3<&-
  wait "$jp"; r=$?
  # A watchdog that is stopping the job ignores this and finishes (KILL to what is left) first.
  kill "$dp" 2>/dev/null; wait "$dp" 2>/dev/null; jp="" dp=""
else
  zsh -lc "$cmd"; r=$?
fi
[ $r -eq 75 ] && touch "$ran.rc" 2>/dev/null
trap - HUP INT TERM
done_job $r
[ $r -eq 75 ] && exit 76
exit $r'

# On a test Mac: takes a free slot (or both, $2 = w) without waiting and runs inner there;
# exit 75 = no slot (lockf -t 0 exits 75 when the lock is taken; inner never does) or the
# command's own 75 (inner's 76 with its .rc). The caller asks which after a 75: $3 is there when
# the command exited 75, $3.busy when nothing ran, so any exit status passes through unchanged and
# only a positive "nothing ran" allows another try.
# A simulator job ($2 = s) tries only the host's first plain_cap slots. A build job (b) on a host
# with a cap (plain_cap 1) tries only the build-only slot, so a simulator job never waits behind a
# build while a slot is free (2026-12-15); on a host without one it tries slot 2 first.
# A phone job (plain_colock, the phone's lock) takes that lock first, then the slot.
# $1 inner, $2 need (s, b, w), $3 the started-path (a name in the host's tmp folder), $4 the host's
# alias, $5 the job's ticket, then inner's folder, lane, queued, command
outer='inner=$1 n=$2 ran=${PLAIN_REMOTE_TMP:-/tmp}/$3 label=$4 ticket=$5 t=${PLAIN_REMOTE_TMP:-/tmp}; shift 5
# Nothing ran: say so with a file of its own ($3.busy), so that only positive evidence ever lets
# the caller try again; missing evidence (a /tmp cleaner, a reboot) means "may have run".
busy() { touch "$ran.busy"; exit 75; }
# The command ran and ended $1: pass it on (its own 75 as 75, with $3 for the caller). A 77 of inner
# with its .stale: the go was stale (see inner), nothing ran.
ended() {
  if [ "$1" = 77 ] && [ -e "$ran.stale" ]; then rm -f "$ran.stale"; busy; fi
  if [ "$1" = 76 ] && [ -e "$ran.rc" ]; then rm -f "$ran.rc"; touch "$ran"; exit 75; fi
  rm -f "$ran.rc" "$ran.stale"; exit "$1"; }
if [ "$n" = w ]; then
  /usr/bin/lockf -s -t 0 -k "$t/plain-sim-1.lock" /usr/bin/lockf -s -t 0 -k "$t/plain-sim-2.lock" /bin/sh -c "$inner" inner 1+2 "$@" "$ran" "$label" "$ticket"
  r=$?; [ $r -eq 75 ] && busy; ended $r
fi
order="1 2"; [ "$n" = b ] && order="2 1"; [ "${plain_cap:-2}" = 1 ] && { [ "$n" = s ] && order=1; [ "$n" = b ] && order=2; }
# A slot that an older job needs (inner: 77 with .stale, nothing ran) leaves the next one to try.
phone=${plain_colock:+$t/$plain_colock}
for s in $order; do ${phone:+/usr/bin/lockf -s -t 0 -k "$phone"} /usr/bin/lockf -s -t 0 -k "$t/plain-sim-$s.lock" /bin/sh -c "$inner" inner $s "$@" "$ran" "$label" "$ticket"; r=$?
  [ $r -eq 77 ] && [ -e "$ran.stale" ] && { rm -f "$ran.stale"; continue; }
  [ $r -ne 75 ] && ended $r; done
busy'

marked=()
unmark() { for h in $marked; do if [[ $h == local ]]; then rm -f $qtmp/plain-priority.$lane; else $sshq "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; fi; done; }
# Before trying a free slot on <host>: drop the marks everywhere else (the job is about to start;
# the mark on <host> goes from inside its slot). After a lost race (75): put them back.
unmark_others() { (( prio )) || return 0; local keep=$1 h; for h in $marked; do [[ $h == $keep ]] && continue
  if [[ $h == local ]]; then rm -f $qtmp/plain-priority.$lane; else $sshq "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; fi; done; }
remark() { (( prio )) || return 0; local h; for h in $marked; do
  backed_off $h && continue
  on_host $h "$mark_sh" $lane $ticket; done; }
orphaned() { [[ $(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ') == 1 ]]; }
gone() { orphaned && { echo "plain-remote: parent gone; not running" >&2; exit 1; }; return 0; }
# Called once per polling round: stop after PLAIN_REMOTE_TRY's one round or PLAIN_REMOTE_WAIT.
give_up() {
  if (( try_once )) || (( wait_limit && EPOCHSECONDS - queued >= wait_limit )); then
    echo "plain-remote: no free slot$( (( slots == 2 )) && echo s) on $shown after $(( EPOCHSECONDS - queued ))s; not run" >&2
    exit 75
  fi
}
# Runs a sh script on a host: "local" is this Mac, anything else an ssh host. $1 host, $2 script,
# then its arguments.
on_host() {
  local h=$1 script=$2; shift 2
  if [[ $h == local ]]; then /bin/sh -c "$script" sh "$@"
  else $sshq "$h" "/bin/sh -c ${(qq)script} sh ${(j: :)${(qq)@}}" 2>/dev/null; fi
}
# waiton: every host this job may run on ("local" is this Mac's slots); ticketed: the hosts that
# may hold its ticket; backoff[host]: the round until which this job leaves that host alone (its
# sync there failed), so a lane that cannot sync never holds up the jobs behind it.
waiton=() ticketed=() round=0 tries=0 unmarked_off=() down=() withdrawn=()
typeset -A backoff
# While the owner is at this Mac (keyboard or mouse used in the last PLAIN_OWNER_IDLE seconds, 600
# unless set; 0 turns this off), a new job that a test Mac can take does not line up here (owner,
# 2026-12-22). Jobs that run only here (local, fold) still do, one at a time and nice'd. Asked once,
# as the job arrives. Off in the queue's own tests: their result must not hang on who is typing.
owner_idle=${PLAIN_OWNER_IDLE:-$([[ $qtmp == /tmp ]] && print 600 || print 0)}
[[ $owner_idle == <0-> ]] || { echo "plain-remote: PLAIN_OWNER_IDLE is whole seconds" >&2; exit 2; }
owner_here() {
  (( owner_idle && ${#hosts} )) && [[ $host == auto:* && $host != auto:fold ]] || return 1
  local idle=$(/usr/sbin/ioreg -c IOHIDSystem -d 4 2>/dev/null | awk '/"HIDIdleTime"/ { printf "%d", $NF / 1000000000; exit }')
  [[ $idle == <0-> ]] && (( idle < owner_idle ))
}
[[ $host == (local|actions) || $host == auto:* ]] && ! owner_here && [[ $local_sim == 1 || $need == b || $host != auto:* ]] && waiton=(local)
waiton+=($hosts)
# Takes this Mac out of the hosts this job waits for once it is closed, with its ticket and mark.
leave_closed() {
  [[ $host != actions ]] && (( ${waiton[(Ie)local]} )) && closed || return 0
  rm -f $qtmp/plain-queue/local/$ticket ${colock:+$colock.line/$ticket}
  (( ${marked[(Ie)local]} )) && rm -f $qtmp/plain-priority.$lane
  waiton=(${waiton:#local}) ticketed=(${ticketed:#local}) marked=(${marked:#local})
  (( ${#waiton} )) && return 0
  echo "plain-remote: this Mac is closed, use auto:${build_alias[1]:-mac1}" >&2; exit 75
}
backed_off() { (( ${backoff[$1]:--1} >= round )); }
# Puts (or refreshes) this job's ticket on every host it may use, the test Macs in parallel, and
# waits for them (each at most sshq's 30 s), so no put is ever still on its way when the job starts
# or removes its tickets. A test Mac that does not answer is marked down (see drop_tickets) until
# a gate there answers.
putpids=()
put_tickets() {
  local h i hs=() only=${1:-}
  [[ -n $dropper ]] && { wait $dropper 2>/dev/null; dropper=""; }
  putpids=()
  for h in $waiton; do
    [[ -n $only && $h != $only ]] && continue
    backed_off $h && continue
    (( ${down[(Ie)$h]} )) && continue
    # A host whose gate withdrew the ticket (held, busy) gets it back from its own gate only.
    (( ${withdrawn[(Ie)$h]} )) && continue
    (( ${ticketed[(Ie)$h]} )) || ticketed+=($h)
    if [[ $h == local ]]; then on_host local "$put_sh" $ticket $line; continue; fi
    on_host $h "$put_sh" $ticket "" & putpids+=($!) hs+=($h)
  done
  (( ${#putpids} )) || return 0
  for i in {1..${#putpids}}; do wait ${putpids[i]} || { (( ${down[(Ie)${hs[i]}]} )) || down+=(${hs[i]}); }; done
  putpids=()
}
# This Mac's slots run in the checkout itself: one job per checkout at a time (two would share its
# build/), under this lock, taken with the slot.
colock=""
[[ -n $src ]] && colock=$qtmp/plain-local-co.$(print -rn -- $src | cksum | cut -d' ' -f1).lock
# The slots a "local" job waits for: this Mac's own, or the ones for GitHub's Macs, which work the
# same way with a line of their own, one job per lane at a time (its branch there is the lane's).
line=/local pool=local$local_slots
if [[ $host == actions ]]; then
  [[ -n $src ]] || { echo "plain-remote: actions needs a git worktree" >&2; exit 2; }
  settings=$([[ -f $main/scripts/local.env ]] && source $main/scripts/local.env >/dev/null 2>&1; print -r -- "${PLAIN_ACTIONS_SLOTS:-4}|${PLAIN_ACTIONS_DENY:-}")
  local_slots=${PLAIN_ACTIONS_SLOTS:-${settings%%|*}} deny=(${=settings#*|} ${=PLAIN_ACTIONS_DENY:-})
  [[ $local_slots == [1-4] ]] || { echo "plain-remote: PLAIN_ACTIONS_SLOTS is 1 to 4" >&2; exit 2; }
  # The commit is settled here, with the names it goes by: the lane, the folder, the branch (every
  # branch at the commit when none is checked out).
  export PLAIN_ACTIONS_COMMIT=$(git -C $src rev-parse HEAD)
  names=($lane ${src:t} ${(f)"$(git -C $src symbolic-ref -q --short HEAD || git -C $src for-each-ref --format='%(refname:short)' --points-at $PLAIN_ACTIONS_COMMIT refs/heads)"})
  for name in $names; do
    [[ ${(L)name} == *private* ]] || (( ${deny[(Ie)$name]} )) || continue
    echo "plain-remote: this lane runs on the test Macs only" >&2; exit 2
  done
  grep -q PLAIN_ACTIONS_LOCKS $src/scripts/ci.sh 2>/dev/null || { echo "plain-remote: this checkout is from before the actions host: merge dev first" >&2; exit 2; }
  line=/actions pool=actions$local_slots colock=$qtmp/plain-local-co.actions-$lane.lock
  export PLAIN_ACTIONS_LOCKS=$qtmp/plain-local-co.actions- PLAIN_LANE=$lane
  cmd="scripts/ci.sh ${(qq)cmd}"
fi
# Removes this job's tickets, except on $1 (the host it is about to start on: the ticket there
# goes from inside the slot, so a lost race never leaves this job out of that host's line).
# A host whose last gate got no answer (down) is skipped: its ticket there runs out in 90 s, and
# starting on a healthy host never waits for a host that does not answer.
drop_tickets() {
  local keep=${1:-} h beside pids=()
  [[ -n $dropper ]] && { wait $dropper 2>/dev/null; dropper=""; }
  for h in $ticketed; do
    [[ $h == $keep ]] && continue
    (( ${down[(Ie)$h]} )) && continue
    beside=$hostlock; [[ $h == local ]] && beside=$colock
    on_host $h 't=${PLAIN_REMOTE_TMP:-/tmp}; rm -f "$t/plain-queue$2/$1"; case $3 in "") ;; /*) rm -f "$3.line/$1" ;; *) rm -f "$t/$3.line/$1" ;; esac' $ticket "${${(M)h:#local}:+$line}" "$beside" & pids+=($!)
  done
  for h in $pids; do wait $h 2>/dev/null; done
  ticketed=(${keep:+$keep})
}
# The same in the background, as a job is about to start, with its priority marks on the other
# hosts (unmark_others): starting never waits for another host. A lost race (put_tickets) waits
# for it first, so it never removes a ticket or mark put back after it.
dropper=""
drop_tickets_bg() { [[ -n $dropper ]] && { wait $dropper 2>/dev/null; dropper=""; }; ( drop_tickets $1; unmark_others $1 ) & dropper=$!; ticketed=(${1:+$1}); }
napper=""
syncer=""
cleanup() {
  [[ -n $napper ]] && kill $napper 2>/dev/null
  if [[ -n $syncer ]]; then pkill -TERM -P $syncer 2>/dev/null; kill $syncer 2>/dev/null; fi
  # Puts still on their way (a signal came during put_tickets) end first (each at most 30 s), so
  # none of them brings a ticket back after its removal.
  local p; for p in $putpids; do wait $p 2>/dev/null; done
  drop_tickets; unmark
  # Its place in its checkout's line (kept while it ran here) goes as it ends.
  [[ -n $colock ]] && rm -f $colock.line/$ticket
}
# While waiting, a signal (the caller's alarm too: SIGALRM, exit 142) ends the job and takes its
# tickets and marks with it. Before the job starts they go back to the default, so a signal stops
# this process at once, as it always did.
# A signal that comes while a gate is asked (asking) ends the job only once that gate has answered
# (a test Mac's within sshq's 30 s; this Mac's does file checks only, none of them waits): zsh runs a trap at once during a command substitution, and the gate goes on
# after the job's exit, so its heartbeat would put the ticket (and a priority job's mark) back after
# cleanup removed them, holding up the jobs behind it until the ticket runs out.
asking=0 pending=0
on_signal() { (( asking )) && { pending=$1; return 0; }; exit $1; }
waiting_traps() { trap 'on_signal 129' HUP; trap 'on_signal 130' INT; trap 'on_signal 142' ALRM; trap 'on_signal 143' TERM; }
# Asks the gate on host $1 and sets v to its answer, then counts what the gate did: the host
# answers (down), a priority job's mark there (marked), its ticket withdrawn there (withdrawn).
# A signal that came meanwhile ends the job only after that, so cleanup removes all of it.
ask_gate() {
  local h=$1
  asking=1
  if [[ $h == local ]]; then v=$(on_host $h "$gate" $ticket $pool $stale "$colock" $local_cap)
  else
    v=$(on_host $h "$gate" $ticket sim $stale "$hostlock" ${cap[$h]})
    if [[ -z $v ]]; then (( ${down[(Ie)$h]} )) || down+=($h); else down=(${down:#$h}); fi
  fi
  # The gate of a priority job writes its mark there: it is cleaned up with the others.
  (( prio )) && [[ -n $v ]] && ! (( ${marked[(Ie)$h]} )) && marked+=($h)
  if [[ $v == (held|busy) ]]; then (( ${withdrawn[(Ie)$h]} )) || withdrawn+=($h); else withdrawn=(${withdrawn:#$h}); fi
  asking=0
  (( pending )) && exit $pending
  return 0
}
running_traps() { trap - HUP INT ALRM TERM; }
# The pause between polling rounds; a signal ends it at once. After a lost race (the gate said go
# but the slot was taken, often by another job's brief slot check) the next round comes in 2 s.
nap() { sleep $(( quick && poll > 2 ? 2 : poll )) & napper=$!; quick=0; wait $napper 2>/dev/null; napper=""; }
trap cleanup EXIT
leave_closed
if (( prio )); then
  trap 'unmark; exit 130' INT TERM HUP
  # The mark holds this job's ticket: older queue copies see a mark; this version reads the ticket.
  # This Mac's now; a test Mac's from its first gate (which writes it), so a test Mac that does
  # not answer never holds up a free slot here.
  # Counted before it is written, and the caller's alarm handled too: a signal meanwhile still
  # removes it (cleanup).
  if (( ${waiton[(Ie)local]} )); then waiting_traps; marked+=(local); on_host local "$mark_sh" $lane $ticket; fi
fi
# This Mac's slots (plain-local.lock, logged as slot "local", and with PLAIN_LOCAL_SLOTS=2
# plain-local-2.lock, slot "local-2"), nice'd, in the worktree itself: the first free one (a
# simulator job only the first $local_cap; a build job the build-only one first, and only that one
# when the simulator slots are fewer than the slots). 75 = taken.
local_cap=$(sim_cap local)
local_names=(local ${${(M)local_slots:#2}:+local-2})
[[ $need == s ]] && local_names=(${local_names[1,local_cap]})
[[ $need == b ]] && local_names=(${(Oa)local_names})
(( local_cap < ${#local_names} )) && [[ $need == b ]] && local_names=(${local_names[1]})
[[ $host == actions ]] && local_cap=$local_slots local_names=(actions-{1..$local_slots})
run_local() {
  [[ -n $src ]] || { echo "plain-remote: local needs a git worktree" >&2; exit 2; }
  local ran r lock name
  for name in $local_names; do
    lock=$qtmp/plain-local.lock; [[ $name == local-2 ]] && lock=$qtmp/plain-local-2.lock
    [[ $name == actions-* ]] && lock=$qtmp/plain-$name.lock
    ran=$(mktemp $qtmp/plain-queue-rec.XXXXXX) || exit 1
    rm -f $ran
    ( cd "$src" && /usr/bin/lockf -s -t 0 -k $colock /usr/bin/lockf -s -t 0 -k $lock /usr/bin/env stale=$stale plain_gate=$gate plain_pool=$pool plain_cap=$local_cap plain_kind=$kind plain_colock=$colock plain_watch=$grace plain_kill=$kill_wait plain_dog=$dog /usr/bin/nice -n 10 /bin/sh -c "$inner" inner $name "$src" "$lane" $queued "$cmd" $ran ${${(M)host:#actions}:-local} $ticket ) < <(beats); r=$?
    # 75 is only ever "slot taken" (see inner); the command's own 75 comes as 76 with $ran.rc:
    # pass it on, never run it again.
    if (( r == 76 )) && [[ -e $ran.rc ]]; then rm -f $ran.rc; ticketed=(); exit 75; fi
    # 77 with $ran.stale: an older job needs this slot (see inner), nothing ran: the next slot.
    if (( r == 77 )) && [[ -e $ran.stale ]]; then rm -f $ran.stale; continue; fi
    rm -f $ran.rc $ran.stale
    (( r != 75 )) && return $r
  done
  return 75
}
# The Linux test box: PLAIN_LINUX_SLOTS jobs at once (1 to 4, 1 unless set), in the worktree itself
# (the command drives the box over ssh). The first slot is for simulator and emulator jobs, one at a
# time; with more, build jobs (PLAIN_REMOTE_KIND=build) take the others and never the first. A job
# with PLAIN_REMOTE_SLOTS=2 (a timing) takes them all, in one order, so two never hold each other up. The box's ssh host comes from the environment or the main checkout's local.env, never a
# lane copy. A box that does not answer within seconds (in Windows, off, not set up) sends the job
# to a test Mac: the same command, without PLAIN_ON_LINUX. 75 = taken.
if [[ $host == linux ]]; then
  [[ -n $src ]] || { echo "plain-remote: linux needs a git worktree" >&2; exit 2; }
  linux_env=${PLAIN_REPO:-$HOME/plainbrowser}/scripts/local.env
  linux_ssh=${PLAIN_LINUX_HOST:-$(sed -n 's/^PLAIN_LINUX_HOST=\([A-Za-z0-9._@-]*\).*/\1/p' $linux_env 2>/dev/null | head -1)}
  [[ -n $linux_ssh ]] || { echo "plain-remote: $linux_env needs PLAIN_LINUX_HOST for the linux host" >&2; exit 2; }
  linux_fallback=${PLAIN_LINUX_FALLBACK:-auto:mac1}
  if ! perl -e 'alarm shift; exec @ARGV' 20 ssh -o ConnectTimeout=8 -o BatchMode=yes $linux_ssh 'test -x "$HOME/plain-linux-sim/bin/x86sim"' </dev/null >/dev/null 2>&1; then
    echo "plain-remote: the Linux box is away (off, in Windows, or not set up): the job goes to $linux_fallback" >&2
    unset PLAIN_ON_LINUX
    exec zsh ${0:A} $linux_fallback "$lane" "$cmd"
  fi
  export PLAIN_LINUX_HOST=$linux_ssh
  linux_slots=${PLAIN_LINUX_SLOTS:-$(sed -n 's/^PLAIN_LINUX_SLOTS=\([0-9]*\).*/\1/p' $linux_env 2>/dev/null | head -1)}
  linux_slots=${linux_slots:-1}
  [[ $linux_slots == [1-4] ]] || { echo "plain-remote: PLAIN_LINUX_SLOTS is 1 to 4" >&2; exit 2; }
  linux_names=(linux)
  (( linux_slots > 1 )) && [[ $need == b ]] && linux_names=(linux-{2..$linux_slots})
  [[ $need == w ]] && linux_names=(linux-all)
  while true; do
    for name in $linux_names; do
      ran=$(mktemp $qtmp/plain-queue-rec.XXXXXX) || exit 1
      rm -f $ran
      locks=(/usr/bin/lockf -s -t 0 -k $qtmp/plain-${name%-all}.lock)
      [[ $name == linux-all ]] && for (( i = 2; i <= linux_slots; i++ )); do locks+=(/usr/bin/lockf -s -t 900 -k $qtmp/plain-linux-$i.lock); done
      ( cd "$src" && PLAIN_ON_LINUX=1 PLAIN_LANE=$lane $locks /bin/sh -c "$inner" inner $name "$src" "$lane" $queued "$cmd" $ran linux ); r=$?
      if (( r == 76 )) && [[ -e $ran.rc ]]; then rm -f $ran.rc; exit 75; fi
      rm -f $ran.rc
      [[ $r -ne 75 ]] && exit $r
    done
    give_up
    sleep $poll
  done
fi
# A phone wired to this Mac: one job at a time, in the worktree itself. 75 = taken.
if [[ $host == duo || ( $host == device && -z $phone_host ) ]]; then
  phonelock=$qtmp/plain-device.lock; phone=test; [[ $host == duo ]] && { phonelock=$qtmp/plain-duo.lock; phone=duo; }
  while true; do
    ran=$(mktemp $qtmp/plain-queue-rec.XXXXXX) || exit 1
    rm -f $ran
    ( cd "$src" && PLAIN_ON_DEVICE=1 PLAIN_PHONE=$phone /usr/bin/lockf -s -t 0 -k $phonelock /bin/sh -c "$inner" inner device "$src" "$lane" $queued "$cmd" $ran $host ); r=$?
    if (( r == 76 )) && [[ -e $ran.rc ]]; then rm -f $ran.rc; exit 75; fi
    rm -f $ran.rc
    [[ $r -ne 75 ]] && exit $r
    give_up
    sleep $poll
  done
fi
# The results of a phone job on a test Mac: home is the caller's folder, out the job's there.
home="" out="" poller=""
if [[ -n $phone_host && -n ${PLAIN_REMOTE_OUT:-} ]]; then
  home=$PLAIN_REMOTE_OUT; [[ $home == /* ]] || home=$src/$home
  mkdir -p $home || exit 1
  # An answer from an earlier run is never taken for this one's, and one that still goes on (a cut's
  # reinstall) writes here no more: the folder is the newest run's (.owner).
  print -r -- $queued.$$ >$home/.owner
  rm -f $home/verdict $home/restore
fi
owner() { [[ $(cat $home/.owner 2>/dev/null) == $queued.$$ ]]; }
# 0: the verdict is home; 1: there is none yet; 2: no answer, or the folder is another run's now.
fetch_verdict() {
  local v=$($sshq "$1" "cat \$HOME/$out/verdict 2>/dev/null || echo none" </dev/null 2>/dev/null)
  [[ $v == none ]] && return 1
  [[ -n $v ]] && owner || return 2
  print -r -- $v >$home/.verdict.$$ && mv -f $home/.verdict.$$ $home/verdict
}
# While the job runs: the verdict comes home as soon as it is there. It ends with this client.
watch_verdict() { trap - EXIT; zmodload zsh/system; local me=$sysparams[pid]
  while [[ $(ps -o ppid= -p $me 2>/dev/null | tr -d ' ') == $$ ]]; do fetch_verdict $1 && break; sleep $beat; done; }
unwatch() { [[ -n $poller ]] || return 0; pkill -TERM -P $poller 2>/dev/null; kill $poller 2>/dev/null; wait $poller 2>/dev/null; poller=""; }
# However the job ended: the verdict first, then the rest; the folder there goes once it is all here.
bring_home() {
  [[ -n $phone_host ]] || return 0
  [[ -n $home ]] || { echo "plain-remote: what the job wrote stays on ${label[$1]}, in plain-lanes/$lane (PLAIN_REMOTE_OUT=<dir> brings a folder home)" >&2; return 0; }
  unwatch
  # After a lost connection the job may still be ending there: its folder is whole once .done is in it.
  local st="" until=$(( EPOCHSECONDS + 2 * kill_wait + 30 ))
  while st=$($sshq "$1" "cd \$HOME/$out 2>/dev/null || { echo none; exit; }; [ -e .done ] && echo done || echo running" </dev/null 2>/dev/null)
    [[ $st != (done|none) ]] && (( EPOCHSECONDS < until )); do sleep $beat; done
  [[ $st == none ]] && return 0
  fetch_verdict $1
  if (( $? < 2 )) && owner && rsync -az --timeout=300 --exclude /.done --exclude /verdict "$1:$out/" "$home/" && [[ $st == done ]]; then
    $sshq "$1" "rm -rf \$HOME/$out" </dev/null 2>/dev/null
  else echo "plain-remote: the results are not all home (no answer, or a newer run has the folder); they are on ${label[$1]}, in $out" >&2; fi
  return 0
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
  $sshk "$h" "mkdir -p ~/plain-lanes/$lane ~/plain-lanes/$lane/build && /usr/bin/lockf -k -t 60 \${PLAIN_REMOTE_TMP:-/tmp}/plain-lanes-reap.lock touch ~/plain-lanes/$lane/.plain-lane" || return 1
  rsync -az --timeout=300 --delete --exclude build --exclude .build --exclude '*.xcodeproj' --exclude .git \
    --exclude 'scripts/local.env' --exclude /.claude --exclude .swiftpm --exclude DerivedData \
    --exclude node_modules --exclude .DS_Store --exclude /.plain-lane "$src/" "$h:plain-lanes/$lane/" || return 1
  [[ -n $main && -f $main/Config/Signing.local.xcconfig ]] && rsync -az --timeout=300 $main/Config/Signing.local.xcconfig "$h:plain-lanes/$lane/Config/"
  # The snapshot must succeed (check.sh records results by its tree); the reaper after it is best
  # effort.
  $sshk "$h" "cd ~/plain-lanes/$lane && rm -rf .claude && { [ -d .git ] || git init -q; } && { grep -qx /.plain-lane .git/info/exclude 2>/dev/null || { mkdir -p .git/info; echo /.plain-lane >>.git/info/exclude; }; } && { git rm -q --cached --ignore-unmatch .plain-lane >/dev/null 2>&1; true; } && git add -A >/dev/null 2>&1 && { git diff --cached --quiet || git -c user.email=lane@local -c user.name=lane commit -qm snapshot >/dev/null 2>&1; }; snap=\$?
    /bin/sh -c ${(qq)reap} reap $lane; exit \$snap" || return 1
  synced+=($h)
}
if (( sync )); then dir=plain-lanes/$lane; else dir=.; fi
# Arrival order: the ticket goes on every host this job may use before its first try, so a job
# queued right after another one ended lines up behind the jobs already waiting. Each round asks
# every host's gate (one ssh each) and tries the first that says go; the slot locks (lockf -t 0)
# still decide who runs, so a job never runs twice whatever the tickets say.
waiting_traps
# This Mac's ticket first, and its gate asked first: a free slot here is used at once, whatever a
# test Mac answers. The test Macs get theirs (with the same arrival time, so the same place) just
# before their first gate, still before this job's first try there.
put_tickets local
# A phone job outlives its worktree: scripts/tf.sh removes it once the verdict is home.
[[ -n $phone_host ]] && cd /
remote_put=0
quick=0
while true; do
  gone
  (( round++ ))
  leave_closed
  for h in $waiton; do
    if [[ $h != local ]] && (( ! remote_put )); then put_tickets; remote_put=1; fi
    backed_off $h && continue
    # Back from a backoff: a priority job puts its mark there again.
    if (( prio && ${unmarked_off[(Ie)$h]} )); then
      on_host $h "$mark_sh" $lane $ticket && unmarked_off=(${unmarked_off:#$h})
    fi
    (( ${ticketed[(Ie)$h]} )) || ticketed+=($h)
    ask_gate $h
    [[ $v == go ]] || continue
    # Closed while the gate was asked.
    if [[ $h == local ]]; then leave_closed; (( ${waiton[(Ie)local]} )) || continue; fi
    # PLAIN_REMOTE_WAIT is the latest start: a go after it starts nothing (give_up says so).
    (( wait_limit && EPOCHSECONDS - queued >= wait_limit )) && break
    if [[ $h == local ]]; then
      drop_tickets_bg local
      gone
      running_traps
      run_local; r=$?
      if (( r == 75 )); then waiting_traps; put_tickets; remark; quick=1; continue; fi
      ticketed=()
      [[ $host == auto:* ]] && echo "plain-remote: ran on local" >&2
      exit $r
    fi
    if (( sync && ! ${synced[(Ie)$h]} )); then
      # Preparing holds no slot: while it syncs (it can take minutes) the job leaves every line,
      # this host's too, so the jobs behind it use what is free meanwhile. Its tickets come back
      # after with the same names, so it keeps its place.
      drop_tickets
      unmark_others ""
      # In the background: a signal (the caller's time limit) ends the wait at once, and cleanup
      # stops the sync.
      ( trap - EXIT HUP INT ALRM TERM; sync_to $h ) & syncer=$!; wait $syncer; sr=$?; syncer=""
      (( sr )) || synced+=($h)
      # A sync that ran past PLAIN_REMOTE_WAIT starts nothing: the round ends, and give_up says so.
      (( wait_limit && EPOCHSECONDS - queued >= wait_limit )) && break
      if (( sr )); then
        # Out of this host's line for 3 rounds (the ticket comes back after, with its old place).
        echo "plain-remote: could not sync to ${label[$h]}; trying again in a minute" >&2
        backoff[$h]=$(( round + 3 ))
        # Its priority mark would keep older queue copies off this host meanwhile: it goes too.
        if (( prio && ${marked[(Ie)$h]} )); then
          $sshq "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/plain-priority.$lane" 2>/dev/null; unmarked_off+=($h)
        fi
        put_tickets
        remark
        continue
      fi
      # Back in every line (marks too), and the gate asked again: a job never starts on an answer
      # older than its sync.
      put_tickets
      remark
      ask_gate $h
      [[ $v == go ]] || continue
    fi
    drop_tickets_bg $h
    gone
    running_traps
    # A record name of its own for every try: an answer is only ever read for the try it is about.
    ran=plain-queue-rec.$lane.$queued.$$.$(( ++tries ))
    # What a phone job gets there: the phone's lock, the desktop session, the phone's names and ids
    # (phone-check.sh refuses the Duo by itself too), the folder for its results.
    extra=""
    if [[ -n $phone_host ]]; then
      extra="plain_colock=$hostlock plain_desk=${(qq)desk} plain_agent=${(qq)desk_agent} PLAIN_ON_DEVICE=1 PLAIN_PHONE=test PLAIN_DEVICE=$PLAIN_DEVICE PLAIN_DUO_DEVICE=$duo_id PLAIN_PHONE_HOST=${label[$h]}"
      if [[ -n $home ]]; then
        out=plain-lanes/$lane/build/device-out/$queued.$$.$tries
        extra+=" PLAIN_REMOTE_OUT=\$HOME/$out"
        watch_verdict $h & poller=$!
      fi
    fi
    # The heartbeat goes on its stdin (see the top). ssh gives up on a dead connection after about
    # the same grace as the watchdog.
    ssh -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=$(( (grace + 29) / 30 )) "$h" "stale=$stale plain_watch=$grace plain_kill=$kill_wait plain_dog=${(qq)dog} plain_cap=${cap[$h]} plain_kind=$kind plain_pool=sim plain_gate=${(qq)gate} $extra /bin/sh -c ${(qq)outer} outer ${(qq)inner} $need $ran ${(qq)label[$h]} $ticket ${(qq)dir} ${(qq)lane} $queued ${(qq)cmd}" < <(beats)
    r=$?
    # 75: busy, or the command itself exited 75 (then it ran: pass it on, never run it again).
    if (( r == 75 )); then
      # Did the command run (and exit 75) or was the slot busy? Only a clear "busy" allows another
      # try; an answer that never comes ends the job (exit 1), so nothing ever runs twice.
      st=""
      for i in 1 2 3; do
        # Read only: an answer lost on the way must not turn "ran" into "busy" on the next try.
        st=$($sshq "$h" "f=\${PLAIN_REMOTE_TMP:-/tmp}/$ran; if [ -e \$f ]; then echo ran; elif [ -e \$f.busy ]; then echo busy; else echo unknown; fi" 2>/dev/null) && [[ -n $st ]] && break
        st=""; sleep 5
      done
      [[ -n $st ]] && $sshq "$h" "rm -f \${PLAIN_REMOTE_TMP:-/tmp}/$ran \${PLAIN_REMOTE_TMP:-/tmp}/$ran.busy \${PLAIN_REMOTE_TMP:-/tmp}/$ran.rc" 2>/dev/null
      if [[ $st == ran ]]; then
        ticketed=()
        bring_home $h
        echo "plain-remote: ran on ${label[$h]}" >&2; exit 75
      fi
      [[ $st == busy ]] || { echo "plain-remote: ${label[$h]}: no record of whether the job ran after exit 75; it may have, not retrying" >&2; exit 1; }
    fi
    # 255: ssh failed, perhaps before the job started: its ticket there goes at exit (cleanup).
    if (( r != 75 )); then (( r == 255 )) || ticketed=(); bring_home $h; [[ ${#waiton} -gt 1 ]] && echo "plain-remote: ran on ${label[$h]}" >&2; exit $r; fi
    unwatch
    waiting_traps
    put_tickets
    remark
    quick=1
  done
  gone
  give_up
  nap
done
