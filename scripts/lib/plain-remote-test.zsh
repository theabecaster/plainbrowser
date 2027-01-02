#!/bin/zsh
# Tests for the shared job queue, scripts/lib/plain-remote.zsh, with fake hosts in a temp folder.
# No test Mac, no real slot: a stub `ssh` on PATH runs each "remote" command here with that fake
# host's own HOME and lock folder (PLAIN_REMOTE_TMP), and this Mac's slots use a folder of their
# own too. Nothing touches /tmp/plain-*, ~/plain-lanes or ~/Library/Logs. Runs in about a minute:
# several tests at a time, each in a process, a folder and fake hosts of its own.
#   zsh scripts/lib/plain-remote-test.zsh [test ...]     (default: every test)
# PLAIN_REMOTE_TEST_JOBS=<n> runs n tests at a time (default 12; 1 for one after the other).
# PLAIN_REMOTE_UNDER_TEST=<file> tests another copy of the queue. Exit status: 0 when all pass.
# scripts/check.sh --lint runs it.
set -uo pipefail
setopt null_glob
zmodload zsh/datetime
queue=${PLAIN_REMOTE_UNDER_TEST:-${0:A:h}/plain-remote.zsh}
[[ -f $queue ]] || { print -u2 "no queue script at $queue"; exit 2; }
self=${0:A}
T=$(mktemp -d -t plain-remote-test) || exit 2
T=${T:A}
# The run's owner: its pid and that process's start time, so a reused pid never reads as this run.
# (Unquoted: one space between words, none around, however ps pads its column.)
started_at() { print -r -- $(ps -o lstart= -p $1 2>/dev/null); }
owner_start=$(started_at $$)
print -r -- "$$ $owner_start" >$T/owner
# The run that started this one for one of its tests (pid and start time): this one ends with it.
parent=${PLAIN_REMOTE_TEST_PARENT:-}; unset PLAIN_REMOTE_TEST_PARENT
[[ -n ${PLAIN_REMOTE_TEST_KEEP:-} ]] && : >$T/keep
# A run killed outright (SIGKILL: no trap runs) leaves its folder. Removed here only when it is
# surely one of these runs, surely over: its owner file names a pid whose process is gone or
# started at another time, it is over 10 minutes old, and it was not kept on purpose. A folder
# without an owner file (a copy from before 2026-12-15 may still be running) is left alone.
for d in ${T:h}/plain-remote-test.*(N/); do
  [[ $d == $T || ! -s $d/owner || -e $d/keep ]] && continue
  read -r opid ostart <$d/owner || continue
  [[ $opid == <-> && -n $ostart ]] || continue
  # Over only when ps says so: no such process, or one that started at another time.
  if ps -p $opid >/dev/null 2>&1; then now=$(started_at $opid); [[ -n $now && $now != $ostart ]] || continue; fi
  [[ -n $(find $d -maxdepth 0 -mmin +10 2>/dev/null) ]] || continue
  chmod -R u+w $d 2>/dev/null; rm -rf $d
done
# Every loop a test starts ends with $T/stop, and with $T itself: the folder may go before a loop
# nobody waits for looks again.
pids=() holds=()
fails=0 checks=0 current=""

# Ends everything this test started: holds freed, job commands told to stop; a queue process still
# waiting after 15 s is stopped (only this test's own processes, by pid).
alive_any() { local p; for p in $pids; do kill -0 $p 2>/dev/null && return 0; done; return 1; }
stop_all() {
  local f p
  touch $T/stop
  for f in $T/hold.*; do touch $T/free.${${f:t}#hold.}; done
  within '! alive_any' 15
  for f in $T/pid.*(N) ; do kill $(<$f) 2>/dev/null; done
  for p in $pids; do kill $p 2>/dev/null; done
  # Children the BG=1 jobs started, by their recorded pid, if a test left one running.
  for f in $T/child.*(N) $T/cmdpid.*(N); do kill -KILL $(<$f) 2>/dev/null; done
  wait 2>/dev/null
  pids=()
}
cleanup() { stop_all; chmod -R u+w $T 2>/dev/null; if [[ -n ${PLAIN_REMOTE_TEST_KEEP:-} ]]; then print "kept $T"; else rm -rf $T; fi; }
trap cleanup EXIT
trap 'exit 130' INT TERM
trap 'exit 129' HUP
# The run killed outright (SIGKILL, a batch restart): no trap runs, and its fake-lock holders and
# loops wait for $T/stop or a free file for ever (2026-12-12: four lockf/sh waiters ran 3 h on a
# test Mac). This watcher outlives the test only to end what the test started, then its folder.
# Disowned (&!), so stop_all's `wait` never waits for it.
( trap '' HUP INT TERM
  # $$ is the test's own pid in a subshell too; its start time tells it from a reused pid.
  # Gone only when two looks a second apart agree, so one failed `ps` never ends a live run.
  while :; do
    if [[ -n $parent && $(started_at ${parent%% *}) != ${parent#* } ]]; then
      sleep 1; [[ $(started_at ${parent%% *}) == ${parent#* } ]] || { [[ $(started_at $$) == $owner_start ]] && kill $$; parent=""; }
    fi
    [[ $(started_at $$) == $owner_start ]] && { sleep 1; continue; }
    sleep 1; [[ $(started_at $$) == $owner_start ]] || break
  done
  [[ -d $T && -s $T/owner ]] || exit 0
  touch $T/stop; for f in $T/hold.*(N); do touch $T/free.${${f:t}#hold.}; done
  sleep 5
  # Still running: this run's queued jobs (pid.*, a stopped one resumed so it can end) and any
  # fake-lock holder (lockf or sh naming this run's folder) that missed its stop file.
  # A job's own children too (stopped_waiter stops them with it): each resumed and ended.
  ours() {
    local f p c
    for f in $T/pid.*(N); do
      p=$(<$f); ps -o command= -p $p 2>/dev/null | grep -qF -- "$T/" || continue
      print $p; for c in $(pgrep -P $p); do print $c; pgrep -P $c; done
    done
    pgrep -f "^(/usr/bin/lockf|/bin/sh -c) .*$T/"
  }
  left=($(ours)); (( ${#left} )) && { kill -CONT $left; kill $left; } 2>/dev/null
  sleep 2
  left=($(ours)); (( ${#left} )) && kill -KILL $left 2>/dev/null
  [[ -e $T/keep ]] && exit 0
  chmod -R u+w $T 2>/dev/null; rm -rf $T
) </dev/null >/dev/null 2>&1 &!

mkdir -p $T/bin $T/repo $T/repo2 $T/kept
for h in local fake1 fake2; do mkdir -p $T/hosts/$h/home $T/hosts/$h/tmp; done
git -C $T/repo init -q; git -C $T/repo2 init -q
# ssh [-o opt]... <host> <command...>: like ssh, joins the words and runs them in the host's shell.
# Every command is logged (ssh.log, one line, host first). While drop-ack exists, the next
# "did it run?" question after an exit 75 runs but its answer is lost (ssh exit 255), once.
cat >$T/bin/ssh <<EOF
#!/bin/zsh
while [[ \$1 == -* ]]; do case \$1 in -o) shift 2 ;; *) shift ;; esac; done
h=\$1; shift
root=$T/hosts/\$h
[[ -d \$root && \$h != local && ! -e $T/down.\$h ]] || { sleep 1; print -u2 "ssh: Could not resolve hostname \$h"; exit 255; }
# While hang.<host> exists, that host takes every connection (noted in hung.<host>) and never answers.
[[ -e $T/hang.\$h ]] && { : >$T/hung.\$h; while [[ -e $T/hang.\$h && ! -e $T/stop ]]; do sleep 0.1; done; exit 255; }
print -r -- "\$h \${\${*//\$'\\n'/ }[1,4000]}" >>$T/ssh.log
cd \$root/home
# While stall-sync exists, a sync's first step hangs (its pid in stall.pid) until stall-sync goes.
if [[ -e $T/stall-sync && "\$*" == *"plain-lanes-reap.lock touch"* ]]; then
  print \$\$ >$T/stall.pid; while [[ -e $T/stall-sync && ! -e $T/stop ]]; do sleep 0.1; done
fi
# While stall-gate exists, a gate asked while waiting (not the outer try, which carries the gate in
# its environment) hangs before it runs (its pid in gate.pid), then runs once stall-gate goes.
if [[ -e $T/stall-gate && "\$*" == *PLAIN_REMOTE_GATE_HOOK* && "\$*" != *plain_gate=* ]]; then
  print \$\$ >$T/gate.pid; while [[ -e $T/stall-gate && ! -e $T/stop ]]; do sleep 0.1; done
fi
# While eat-ran exists, the host's tmp folder loses the job's records before that question.
if [[ -e $T/eat-ran && "\$*" == *"echo ran"* ]]; then rm -f \$root/tmp/plain-remote-ran.*(N) \$root/tmp/plain-queue-rec.*(N); fi
if [[ -e $T/drop-ack && "\$*" == *"echo ran"* ]]; then
  rm -f $T/drop-ack
  env HOME=\$root/home PLAIN_REMOTE_TMP=\$root/tmp /bin/zsh -fc "\$*" >/dev/null 2>&1
  exit 255
fi
# A job's run (it carries plain_watch=) gets its stdin through relay, the connection: while
# mute.<host> exists nothing passes (a network loss), and cut.<host> closes it (a dead connection).
if [[ "\$*" == *plain_watch=* ]]; then
  exec env HOME=\$root/home PLAIN_REMOTE_TMP=\$root/tmp /bin/zsh -fc "\$*" < <(perl $T/bin/relay $T/mute.\$h $T/cut.\$h)
fi
exec env HOME=\$root/home PLAIN_REMOTE_TMP=\$root/tmp /bin/zsh -fc "\$*"
EOF
chmod +x $T/bin/ssh
cat >$T/bin/relay <<'EOF'
use strict; my ($mute, $cut) = @ARGV;
while (1) {
  exit 0 if -e $cut;
  my $rin = ""; vec($rin, 0, 1) = 1;
  next unless select(my $r = $rin, undef, undef, 0.2) > 0;
  my $k = sysread(STDIN, my $b, 4096); exit 0 unless $k;
  next if -e $mute;
  syswrite(STDOUT, $b) or exit 0;
}
EOF
# launchctl: the desktop session of a fake host. An agent runs in a session of its own, with none of
# its starter's environment, until it is booted out; its pid is in agents/<name>, and agents.log names
# all that ever ran. While logged-out exists nobody is logged in.
mkdir -p $T/agents
cat >$T/bin/launchctl <<EOF
#!/bin/zsh
n=\${2##*/} A=$T/agents
case \$1 in
  print) [[ \$2 == gui/<-> ]] && { [[ ! -e $T/logged-out ]]; exit; }; [[ -e \$A/\$n ]] ;;
  bootstrap)
    [[ \$3 != */LaunchAgents/* ]] || exit 1
    n=\$(plutil -extract Label raw \$3) args=(\${(f)"\$(plutil -extract ProgramArguments json -o - \$3 | jq -r '.[]')"})
    env -i PATH=$T/bin:/usr/bin:/bin:/usr/sbin:/sbin HOME=/var/empty perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' \$args </dev/null >/dev/null 2>&1 &
    print \$! >\$A/\$n; print \$n >>$T/agents.log ;;
  bootout)
    [[ -e \$A/\$n ]] || exit 3
    p=\$(<\$A/\$n); kill \$p 2>/dev/null
    for i in {1..50}; do kill -0 \$p 2>/dev/null || break; sleep 0.1; done
    rm -f \$A/\$n; kill -KILL -- -\$p 2>/dev/null; true ;;
esac
EOF
chmod +x $T/bin/launchctl
export PATH=$T/bin:$PATH HOME=$T/hosts/local/home PLAIN_REMOTE_TMP=$T/hosts/local/tmp
export PLAIN_BUILD_HOSTS="mac1=fake1 mac2=fake2" PLAIN_LOCAL_SLOTS=2 PLAIN_REMOTE_SYNC=0 PLAIN_REMOTE_POLL=1 PLAIN_REMOTE_STALE=30
unset ZDOTDIR PLAIN_PRIORITY PLAIN_REMOTE_SLOTS PLAIN_REMOTE_WAIT PLAIN_REMOTE_TRY PLAIN_TEST_HOST PLAIN_LANE PLAIN_REMOTE_KIND PLAIN_SIM_SLOTS PLAIN_LOCAL_SIM PLAIN_REMOTE_GATE_HOOK PLAIN_REMOTE_BEAT PLAIN_REMOTE_GRACE PLAIN_REMOTE_KILL PLAIN_ACTIONS_SLOTS PLAIN_ACTIONS_DENY PLAIN_PHONE_HOST PLAIN_REMOTE_OUT PLAIN_DEVICE PLAIN_DUO_DEVICE PLAIN_REPO PLAIN_PHONE PLAIN_ON_DEVICE DIRHELPER_USER_DIR_SUFFIX
# The need field of the one-slot tickets the tests make by hand (an older copy under test may
# spell it another way: PLAIN_REMOTE_TEST_ONE).
one=${PLAIN_REMOTE_TEST_ONE:-s}

ok() { (( checks++ )); print "  ok   $1"; }
bad() { (( checks++, fails++ )); print "  FAIL $1"; }
check() { local what=$1; shift; if "$@"; then ok $what; else bad $what; fi; }
# Waits up to $2 seconds for the condition in $1 (a command line).
within() { local end=$(( EPOCHSECONDS + $2 )); until eval "$1"; do (( EPOCHSECONDS > end )) && return 1; sleep 0.1; done; }
# Waits for something that must happen. How long it takes says how busy the Mac is, not whether the
# queue is right, so the limit only ends a wait for what never comes: 180 s, or $2 when longer
# (under the 300 s that a job's child lives by itself, see BG=).
wait_for() { within "$1" $(( ${2:-0} > 180 ? $2 : 180 )); }
started() { grep -qx "start:$1" $T/events 2>/dev/null; }
ran_count() { grep -cx "start:$1" $T/events 2>/dev/null; }
finished() { [[ -f $T/rc.$1 ]]; }
rc_of() { cat $T/rc.$1 2>/dev/null; }
# start:$1 is logged before start:$2.
before() { local a b; a=$(grep -nx "start:$1" $T/events | cut -d: -f1); b=$(grep -nx "start:$2" $T/events | cut -d: -f1); [[ -n $a && -n $b ]] && (( a < b )); }
no_marks() { local m=($T/hosts/*/tmp/plain-priority.*); (( ${#m} == 0 )); }
tickets() { find $T/hosts/$1/tmp/plain-queue -type f ! -name '.*' 2>/dev/null | wc -l | tr -d ' '; }
# Job $1 has its ticket in test Mac $2's line (in_line), or in its checkout's line on this Mac (co_line).
in_line() { local f=($T/hosts/$2/tmp/plain-queue/*.[sbw].${1%%+*}(N)); (( ${#f} )); }
co_line() { local f=($T/hosts/local/tmp/plain-local-co.*.lock.line/*.[sbw].${1%%+*}(N)); (( ${#f} )); }
# A ticket is dead after PLAIN_REMOTE_STALE seconds without a refresh. A live waiter refreshes it
# every round: a polling pause plus one gate per host, seconds each on a loaded Mac. So the tests
# keep it at 30 s (no live ticket ever reads as dead; a test removes or backdates a hand-made ticket
# itself), and only the tests of a waiter's ticket running out set it short (dead_soon): 6 s.
dead_soon() { export PLAIN_REMOTE_STALE=6; }

# job <name> <host> [VAR=value ...]: queues a job in lane <name> (the lane is the part before a
# "+": a+2 is lane a's second job) that logs start:<name>, waits for go.<name>, logs end:<name> and
# exits with $T/exit.<name> (default 0). Leading QUEUE=<file> runs that copy of the queue, DIR=<dir>
# runs it from that checkout (default $T/repo), PRE=<shell> runs that just before the exit, BG=1
# starts a child first (its pid in child.<name>, the command's in cmdpid.<name>), BG=2 one that
# ignores TERM, in a process group of its own. Its exit status
# lands in rc.<name>, its pid in pid.<name>.
job() {
  local name=$1 h=$2 q=$queue d=$T/repo pre=true bg=""; shift 2
  while [[ ${1:-} == (QUEUE|DIR|PRE|BG)=* ]]; do
    case $1 in QUEUE=*) q=${1#QUEUE=} ;; DIR=*) d=${1#DIR=} ;; PRE=*) pre=${1#PRE=} ;; BG=*) bg="sleep 300 & echo \$! >$T/child.$name; echo \$\$ >$T/cmdpid.$name; "
      [[ $1 == BG=2 ]] && bg="perl -e '\$SIG{TERM} = \"IGNORE\"; setpgrp(0, 0); sleep 300' & echo \$! >$T/child.$name; echo \$\$ >$T/cmdpid.$name; " ;; esac; shift
  done
  local cmd="$bg echo start:$name >>$T/events; while [ ! -e $T/go.$name ] && [ ! -e $T/stop ] && [ -d $T ]; do sleep 0.1; done; echo end:$name >>$T/events; $pre; exit \$(cat $T/exit.$name 2>/dev/null || echo 0)"
  # wait also returns (145, SIGSTOP) when the job is stopped (stopped_waiter): then its status at its end.
  ( cd $d && env "$@" zsh $q $h ${name%%+*} $cmd >$T/out.$name 2>&1 & local p=$! r; print $p >$T/pid.$name
    wait $p; r=$?; while kill -0 $p 2>/dev/null; do sleep 0.1; done; (( r == 145 )) && { wait $p; r=$?; }; print $r >$T/rc.$name ) &
  pids+=($!)
  wait_for "[[ -s $T/pid.$name ]]" 30 || bad "job $name started"
}
go() { local n; for n; do touch $T/go.$n; done; }
# hold <host> <lock>: takes a slot's lock directly (as a running job would) until free <host> <lock>.
hold() {
  /usr/bin/lockf -k $T/hosts/$1/tmp/$2 /bin/sh -c "while [ ! -e $T/free.$1-$2 ] && [ ! -e $T/stop ] && [ -d $T ]; do sleep 0.1; done" &
  pids+=($!); : >$T/hold.$1-$2
  wait_for "! /usr/bin/lockf -s -t 0 -k $T/hosts/$1/tmp/$2 true" 30 || bad "hold $1 $2"
}
free() { touch $T/free.$1-$2; wait_for "/usr/bin/lockf -s -t 0 -k $T/hosts/$1/tmp/$2 true" 30 || bad "free $1 $2"; }
reset_hosts() {
  local h
  stop_all
  unset PLAIN_REPO PLAIN_REMOTE_GATE_HOOK PLAIN_SIM_SLOTS PLAIN_LOCAL_SIM PLAIN_REMOTE_BEAT PLAIN_REMOTE_GRACE PLAIN_REMOTE_KILL
  export PLAIN_REMOTE_POLL=1 PLAIN_REMOTE_STALE=30
  [[ -n ${PLAIN_REMOTE_TEST_KEEP:-} ]] && cp $T/out.* $T/kept/ 2>/dev/null; rm -f $T/hooked $T/b-dead $T/stop $T/ssh.log $T/eat-ran $T/stall-sync $T/stall.pid $T/stall-gate $T/gate.pid $T/drop-ack $T/down.* $T/hang.* $T/hung.* $T/mute.* $T/cut.* $T/child.* $T/cmdpid.* $T/events $T/go.* $T/rc.* $T/pid.* $T/out.* $T/exit.* $T/hold.* $T/free.*
  for h in local fake1 fake2; do rm -rf $T/hosts/$h/tmp/* $T/hosts/$h/home/*(N) $T/hosts/$h/home/.*(N); done
}

# A lane that queues its next job right after one ends waits behind the job already waiting.
test_chain() {
  export PLAIN_REMOTE_POLL=3
  hold fake1 plain-sim-2.lock
  job a mac1
  check "first job starts" wait_for "started a" 30
  job w mac1
  check "the second job is in line" wait_for "in_line w fake1" 60
  go w a+2
  ( wait_for "finished a" 60 && job a+2 mac1 ) &
  pids+=($!)
  go a
  check "the waiter and the chained job both run" wait_for "started w && started a+2" 60
  check "the waiter runs before the chained job" before w a+2
}

# A live ticket of an older waiter holds the slot; a ticket nobody refreshes is dead and removed.
# The ghost's time says how live it is, with no clock in the test: an hour ahead, it is fresh for
# that hour; an hour back, it is dead at once.
test_tickets() {
  hold fake1 plain-sim-2.lock  # one free slot, which the older (ghost) waiter's ticket claims
  mkdir -p $T/hosts/fake1/tmp/plain-queue
  local ghost=$T/hosts/fake1/tmp/plain-queue/1.1000.1.$one.ghost
  : >$ghost; touch -t $(date -v+1H +%Y%m%d%H%M.%S) $ghost
  go j
  job j mac1
  check "the job is in line" wait_for "in_line j fake1" 60
  sleep 3
  check "a live older ticket keeps a newer job waiting" eval '! started j'
  touch -t $(date -v-1H +%Y%m%d%H%M.%S) $ghost
  check "a dead ticket is ignored" wait_for "started j" 60
  check "a dead ticket is removed" eval "[[ ! -e $ghost ]]"
  check "the job exits 0" wait_for "finished j && [[ \$(rc_of j) == 0 ]]" 30
  rm -f $ghost
  # A waiter stopped by its caller's alarm (exit 142) takes its ticket with it.
  hold fake1 plain-sim-1.lock
  job k mac1
  check "a waiting job has a ticket" wait_for "[[ \$(tickets fake1) == 1 ]]" 60
  kill -ALRM $(<$T/pid.k)
  check "SIGALRM stops the waiter with 142" wait_for "finished k && [[ \$(rc_of k) == 142 ]]" 80
  check "SIGALRM removes its ticket" eval "[[ \$(tickets fake1) == 0 ]]"
  check "the stopped waiter never ran" eval '! started k'
}

# A priority job goes ahead of an older normal one; priority jobs keep their arrival order.
test_priority() {
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  go n p1 p2
  job n mac1
  check "the normal job is in line" wait_for "in_line n fake1" 60
  job p1 mac1 PLAIN_PRIORITY=1
  check "the first priority job is in line" wait_for "in_line p1 fake1" 60
  job p2 mac1 PLAIN_PRIORITY=1
  check "the second priority job is in line" wait_for "in_line p2 fake1" 60
  free fake1 plain-sim-1.lock
  check "all three run" wait_for "finished n && finished p1 && finished p2" 60
  check "priority before an older normal job" before p1 n
  check "the older priority job first" before p1 p2
  check "the second priority job before the normal one" before p2 n
  check "no priority mark left" no_marks
}

# A command exits 75 and the host keeps no record of it (its tmp folder was cleaned, here: made
# read-only after the command removed what was there): a slot taken is never assumed, the job does
# not run again, on the host's other slot or later.
test_lost_record() {
  print 75 >$T/exit.lr
  go lr
  job lr mac1 'PRE=rm -f "$PLAIN_REMOTE_TMP"/plain-remote-ran.*(N) "$PLAIN_REMOTE_TMP"/plain-queue-rec.*(N); chmod 555 "$PLAIN_REMOTE_TMP"'
  check "the job ends" wait_for "finished lr" 60
  chmod 755 $T/hosts/fake1/tmp
  check "it ran exactly once" eval "[[ \$(ran_count lr) == 1 ]]"
  check "it ends with 76 (its 75, with the record lost), not run again" eval "[[ \$(rc_of lr) == 76 ]]"
}

# A waiter stopped (suspended) holds nothing but its ticket: when that runs out the next job runs,
# and once resumed the stopped one runs too, each once.
test_stopped_waiter() {
  dead_soon
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  go sw1 sw2
  job sw1 mac1
  check "the first job is in line" wait_for "in_line sw1 fake1" 60
  local qp=$(<$T/pid.sw1)
  kill -STOP $qp $(pgrep -P $qp)
  job sw2 mac1
  free fake1 plain-sim-1.lock
  check "the next job runs once the stopped one's ticket runs out" wait_for "finished sw2" 60
  check "the stopped one has not run" eval '! started sw1'
  kill -CONT $(pgrep -P $qp) $qp
  check "resumed, it runs" wait_for "finished sw1" 60
  check "each ran once, with exit 0" eval "[[ \$(ran_count sw1)\$(ran_count sw2)\$(rc_of sw1)\$(rc_of sw2) == 1100 ]]"
}

# Records of jobs killed outright are removed in time: a mark of this version nobody wrote again,
# and old "nothing ran"/"exit 75" records. An empty mark (an older queue copy's, under 3 hours old)
# and an older copy's job record stay.
test_debris() {
  local tq=$T/hosts/fake1/tmp old=$(date -v-190M +%Y%m%d%H%M.%S) older=$(date -v-2d +%Y%m%d%H%M.%S)
  print 1.1.1.1.dead >$tq/plain-priority.dead; touch -t $old $tq/plain-priority.dead
  : >$tq/plain-priority.oldcopy; touch -t $(date -v-10M +%Y%m%d%H%M.%S) $tq/plain-priority.oldcopy
  : >$tq/plain-queue-rec.x.1.1.1.busy; : >$tq/plain-queue-rec.x.1.1.2; : >$tq/plain-remote-ran.y.1.1
  : >$tq/.plain-priority.dead.123; touch -t $old $tq/.plain-priority.dead.123
  touch -t $older $tq/plain-queue-rec.x.1.1.1.busy $tq/plain-queue-rec.x.1.1.2 $tq/plain-remote-ran.y.1.1
  go db
  job db mac1 PLAIN_PRIORITY=1
  check "the job runs" wait_for "finished db" 40
  check "the dead mark is gone" eval "[[ ! -e $tq/plain-priority.dead ]]"
  check "old records are gone" eval "[[ ! -e $tq/plain-queue-rec.x.1.1.1.busy && ! -e $tq/plain-queue-rec.x.1.1.2 ]]"
  check "a mark's staging file left behind is gone" eval "[[ ! -e $tq/.plain-priority.dead.123 ]]"
  check "the older copy's mark and job record stay" eval "[[ -e $tq/plain-priority.oldcopy && -e $tq/plain-remote-ran.y.1.1 ]]"
}

# A put that arrives late (its ssh was slow) never brings back the ticket of a job that started:
# here the job's first put is sent again after it ended.
test_late_put() {
  go lp
  job lp mac1
  check "the job runs" wait_for "finished lp && [[ \$(rc_of lp) == 0 ]]" 40
  local put=$(grep -m1 '^fake1 .*mkdir -p' $T/ssh.log)
  check "its put was logged" eval "[[ -n \$put ]]"
  ssh fake1 "${put#fake1 }"
  check "sent again after the job, it puts no ticket back" eval "[[ \$(tickets fake1) == 0 ]]"
}

# A test Mac that takes connections but never answers does not hold up a job that can run here.
test_hung_host() {
  : >$T/hang.fake1
  go hh
  job hh auto:mac1
  check "it runs here" wait_for "started hh" 60
  check "without asking the hung host first" eval "[[ ! -e $T/hung.fake1 ]]"
  check "on this Mac" wait_for "finished hh && grep -q 'ran on local' $T/out.hh" 30
}

# A job that starts between a later job's two looks (at the line, then at the slots) is counted
# in that gate, never missed: the later job does not pass an older waiter (here A starts during C's
# first gate, B is older than C and waits).
test_undercount() {
  local q=$T/hosts/fake1/tmp/plain-queue a=1.1000.1.$one.a b=1.1001.1.$one.b toucher
  mkdir -p $q; : >$q/$a; : >$q/$b
  ( while [ ! -e $T/b-dead ] && [ ! -e $T/stop ] && [ -d $T ]; do touch $q/$b; sleep 0.5; done ) &
  toucher=$!; pids+=($toucher)
  export PLAIN_REMOTE_GATE_HOOK="[ -e $T/hooked ] && exit 0; : >$T/hooked; : >$T/hold.fake1-plain-sim-1.lock
    /usr/bin/lockf -k $T/hosts/fake1/tmp/plain-sim-1.lock /bin/sh -c 'while [ ! -e $T/free.fake1-plain-sim-1.lock ] && [ ! -e $T/stop ] && [ -d $T ]; do sleep 0.1; done' </dev/null >/dev/null 2>&1 &
    while /usr/bin/lockf -s -t 0 -k $T/hosts/fake1/tmp/plain-sim-1.lock true; do sleep 0.05; done; rm -f $q/$a"
  go c
  job c mac1
  check "the gate ran the test's step" wait_for "[[ -e $T/hooked ]]" 60
  sleep 4
  check "a job that started between the two looks is counted: the later job waits behind the older one" eval '! started c'
  : >$T/b-dead; wait $toucher; rm -f $q/$b
  check "it runs once the older one is gone" wait_for "finished c && [[ \$(rc_of c) == 0 ]]" 80
  check "once" eval "[[ \$(ran_count c) == 1 ]]"
}

# The answer that decides comes from inside the slot: an older job that lines up after a later
# job's go (it was syncing, or its ticket came late) is not passed.
test_late_older() {
  local q=$T/hosts/fake1/tmp/plain-queue b=1.1000.1.$one.older toucher
  hold fake1 plain-sim-2.lock
  export PLAIN_REMOTE_GATE_HOOK="[ \"\$1\" = go ] || exit 0; [ -e $T/hooked ] && exit 0; : >$T/hooked; mkdir -p $q; : >$q/$b"
  ( while [ ! -e $T/b-dead ] && [ ! -e $T/stop ] && [ -d $T ]; do [ -e $T/hooked ] && touch $q/$b; sleep 0.5; done ) &
  toucher=$!; pids+=($toucher)
  go lo
  job lo mac1
  check "the gate said go" wait_for "[[ -e $T/hooked ]]" 60
  # The try has ended (75, nothing ran) once the job asks the host whether its command ran.
  check "it tried the slot, which said no" wait_for "grep -q '^fake1 stale=' $T/ssh.log && grep -q '^fake1 f=.*echo ran' $T/ssh.log" 60
  check "the job does not pass the older one that lined up after its go" eval '! started lo'
  : >$T/b-dead; wait $toucher; rm -f $q/$b
  check "it runs once the older one is gone" wait_for "finished lo && [[ \$(rc_of lo) == 0 ]]" 80
  check "once" eval "[[ \$(ran_count lo) == 1 ]]"
}

# PLAIN_SIM_SLOTS=mac2=1: one simulator job at a time on mac2; its second slot runs only build jobs
# (PLAIN_REMOTE_KIND=build), which go there even past an older simulator job that waits for the
# first. A build job takes the build-only slot first.
test_sim_cap() {
  export PLAIN_SIM_SLOTS="mac2=1"
  job s1 mac2
  check "a simulator job starts" wait_for "started s1" 30
  job s2 mac2
  sleep 3
  check "a second simulator job waits, the second slot free" eval '! started s2'
  job b1 mac2 PLAIN_REMOTE_KIND=build
  check "a build job takes the second slot past the waiting simulator job" wait_for "started b1" 30
  go s1
  check "the next simulator job runs once the first ends" wait_for "started s2" 30
  go b1 s2
  check "all exit 0" wait_for "finished s1 && finished s2 && finished b1 && [[ \$(rc_of s1)\$(rc_of s2)\$(rc_of b1) == 000 ]]" 30
  local log=$T/hosts/fake2/home/plain-lanes/.queue.log
  check "simulator jobs in slot 1, the build job in slot 2" eval "[[ \$(cut -f1,3 $log 2>/dev/null | sort | tr '\t\n' ': ') == 'b1:2 s1:1 s2:1 ' ]]"
  job b2 mac2 PLAIN_REMOTE_KIND=build
  check "a build job alone takes the build-only slot" wait_for "started b2" 30
  job s3 mac2
  check "so a simulator job runs beside it" wait_for "started s3" 30
  go b2 s3
  check "both exit 0" wait_for "finished b2 && finished s3 && [[ \$(rc_of b2)\$(rc_of s3) == 00 ]]" 30
  check "a kind other than sim or build is refused" eval "( cd $T/repo && PLAIN_REMOTE_KIND=ui zsh $queue mac2 x true 2>/dev/null ); [[ \$? == 2 ]]"
}

# With one simulator slot, a job running in the build-only slot that does not say it is a build job
# (a queue copy from before 2026-12-10 says no kind) counts as a simulator: no simulator job starts
# beside it.
test_sim_cap_old() {
  export PLAIN_SIM_SLOTS="mac2=1"
  hold fake2 plain-sim-2.lock
  go so
  job so mac2
  sleep 3
  check "a simulator job does not start beside a job of unknown kind" eval '! started so'
  free fake2 plain-sim-2.lock
  check "it starts once that job ends" wait_for "finished so && [[ \$(rc_of so) == 0 ]]" 30
}

# The same with a whole-host job on a host with one simulator slot: an older simulator job that
# lines up after its go is not passed.
test_late_older_whole() {
  export PLAIN_SIM_SLOTS="mac2=1"
  local q=$T/hosts/fake2/tmp/plain-queue b=1.1000.1.$one.older toucher
  export PLAIN_REMOTE_GATE_HOOK="[ \"\$1\" = go ] || exit 0; [ -e $T/hooked ] && exit 0; : >$T/hooked; mkdir -p $q; : >$q/$b"
  ( while [ ! -e $T/b-dead ] && [ ! -e $T/stop ] && [ -d $T ]; do [ -e $T/hooked ] && touch $q/$b; sleep 0.5; done ) &
  toucher=$!; pids+=($toucher)
  go lw
  job lw mac2 PLAIN_REMOTE_SLOTS=2
  check "the gate said go" wait_for "[[ -e $T/hooked ]]" 60
  check "it tried the slots, which said no" wait_for "grep -q '^fake2 stale=' $T/ssh.log && grep -q '^fake2 f=.*echo ran' $T/ssh.log" 60
  check "the whole-host job does not pass the older simulator job" eval '! started lw'
  : >$T/b-dead; wait $toucher; rm -f $q/$b
  check "it runs once the older one is gone" wait_for "finished lw && [[ \$(rc_of lw) == 0 ]]" 80
}

# Jobs of one checkout keep their order on this Mac: a job that waited for its checkout goes
# before the checkout's next job queued right after the running one ended.
test_checkout_order() {
  export PLAIN_REMOTE_POLL=4
  job k1 local
  check "the first job starts" wait_for "started k1" 30
  job k2 local
  check "the second job waits in the checkout's line" wait_for "co_line k2" 60
  go k2 k3
  ( wait_for "finished k1" 60 && job k3 local ) &
  pids+=($!)
  go k1
  check "both run" wait_for "finished k2 && finished k3" 60
  check "the job that waited first" before k2 k3
  check "both exit 0" eval "[[ \$(rc_of k2)\$(rc_of k3) == 00 ]]"
}

# A build job's note left behind (its job killed) whose pid now belongs to another process says
# nothing: the job in that slot still counts as a simulator.
test_stale_build_note() {
  export PLAIN_SIM_SLOTS="mac2=1"
  hold fake2 plain-sim-2.lock
  print -r -- "$$" >$T/hosts/fake2/tmp/plain-sim-2.lock.build
  go sn
  job sn mac2
  sleep 3
  check "a simulator job does not start beside it (a note with a live pid only)" eval '! started sn'
  print -r -- "$$ Thu Jan 1 00:00:00 2026" >$T/hosts/fake2/tmp/plain-sim-2.lock.build
  sleep 3
  check "nor with that pid and another start time" eval '! started sn'
  free fake2 plain-sim-2.lock
  check "it starts once that job ends" wait_for "finished sn && [[ \$(rc_of sn) == 0 ]]" 30
}

# A job that waits for its checkout here is out of this Mac's line (another checkout may use the
# free slot), and its tickets on the test Macs do not bring it back.
test_withdrawn() {
  export PLAIN_REMOTE_POLL=3
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock; hold fake2 plain-sim-1.lock; hold fake2 plain-sim-2.lock
  job w1 local
  check "a job runs in the checkout" wait_for "started w1" 30
  job w2 auto:mac1
  check "the next job of the checkout puts its tickets on the test Macs" wait_for "grep -qs '^fake2 .*plain-queue' $T/ssh.log" 30
  local seen=0 end=$(( EPOCHSECONDS + 3 ))
  while (( EPOCHSECONDS < end )); do [[ $(tickets local) == 0 ]] || seen=1; sleep 0.1; done
  check "it has no ticket in this Mac's line meanwhile" eval "(( ! seen ))"
  go w1 w2
  check "both run" wait_for "finished w1 && finished w2" 80
}

# With one simulator slot, a build job never takes the simulator slot, even when the build-only
# slot is busy: a simulator job that comes soon after would wait behind it with that slot empty
# (2026-12-15, test Mac 2). Here the build-only slot runs a build job (its note says so): the new
# build job waits; a simulator job queued after it starts in the simulator slot at once, and the
# build job takes the build-only slot once it frees.
test_build_backfill() {
  export PLAIN_SIM_SLOTS="mac2=1"
  hold fake2 plain-sim-2.lock
  print -r -- "$$ $(started_at $$)" >$T/hosts/fake2/tmp/plain-sim-2.lock.build
  go bb sb
  job bb mac2 PLAIN_REMOTE_KIND=build
  check "the build job is in line" wait_for "in_line bb fake2" 30
  sleep 3
  check "it does not take the simulator slot" eval '! started bb'
  job sb mac2
  check "a later simulator job takes the simulator slot" wait_for "started sb" 30
  free fake2 plain-sim-2.lock
  check "the build job runs once the build-only slot frees" wait_for "finished bb && finished sb && [[ \$(rc_of bb)\$(rc_of sb) == 00 ]]" 30
  check "the build job in slot 2, the simulator job in slot 1" eval "[[ \$(cut -f1,3 $T/hosts/fake2/home/plain-lanes/.queue.log 2>/dev/null | sort | tr '\t\n' ': ') == 'bb:2 sb:1 ' ]]"
}

# The same on this Mac with one simulator slot of two (PLAIN_SIM_SLOTS local=1): a build job uses
# only the second slot.
test_build_local() {
  export PLAIN_SIM_SLOTS="local=1"
  hold local plain-local-2.lock
  go bl
  job bl local PLAIN_REMOTE_KIND=build
  sleep 3
  check "a build job here does not take the simulator slot" eval '! started bl'
  free local plain-local-2.lock
  check "it runs in the second slot once that frees" wait_for "finished bl && [[ \$(rc_of bl) == 0 ]]" 30
  check "logged as slot local-2" eval "[[ \$(cut -f3 $T/hosts/local/home/Library/Logs/plain-queue.log 2>/dev/null) == local-2 ]]"
}

# PLAIN_LOCAL_SIM=0: a simulator job with a choice of Macs never comes here; a build job does, and so does one
# sent to this Mac by name.
test_no_sim_here() {
  local h
  export PLAIN_LOCAL_SIM=0
  for h in fake1 fake2; do hold $h plain-sim-1.lock; hold $h plain-sim-2.lock; done
  go ns nb nl
  job ns auto:mac2
  sleep 3
  check "a simulator job waits for a test Mac with this Mac free" eval '! started ns'
  check "it holds no ticket here" eval '! ls $T/hosts/local/tmp/plain-queue/local 2>/dev/null | grep -q "\.ns$"'
  job nb auto:mac2 PLAIN_REMOTE_KIND=build
  check "a build job runs here" wait_for "finished nb && [[ \$(rc_of nb) == 0 ]]" 30
  job nl local
  check "a job for this Mac by name runs here" wait_for "finished nl && [[ \$(rc_of nl) == 0 ]]" 30
  check "each in a slot of this Mac" eval "[[ \$(cut -f1,3 $T/hosts/local/home/Library/Logs/plain-queue.log 2>/dev/null | tr '\t\n' '  ') == 'nb local-2 nl local ' ]]"
  free fake2 plain-sim-1.lock
  check "the simulator job runs on the test Mac" wait_for "finished ns && [[ \$(rc_of ns) == 0 ]]" 30
  check "logged there" eval 'logged ns $T/hosts/fake2/home/plain-lanes/.queue.log'
}

# A client that ends while its job runs ends that job on the host, its whole process tree, and
# frees its slot, lease and build note; the job is logged. A short silence on the connection does
# not (client_silent). A child that ignores TERM, in a group of its own, gets KILL later (30 s, here
# 3).
job_gone() { [[ -s $T/cmdpid.$1 && -s $T/child.$1 ]] && ! kill -0 $(<$T/cmdpid.$1) 2>/dev/null && ! kill -0 $(<$T/child.$1) 2>/dev/null; }
leases() { find $T/hosts/$1/home/plain-lanes/.leases -type f 2>/dev/null | wc -l | tr -d ' '; }
logged() { cut -f1 $2 2>/dev/null | grep -qx $1; }
test_client_gone() {
  export PLAIN_REMOTE_BEAT=1 PLAIN_REMOTE_KILL=3 PLAIN_SIM_SLOTS="mac2=1"
  local log1=$T/hosts/fake1/home/plain-lanes/.queue.log log2=$T/hosts/fake2/home/plain-lanes/.queue.log
  # TERM to the client of a build job (it has a build note).
  job ct mac2 BG=2 PLAIN_REMOTE_KIND=build
  check "TERM: the job runs" wait_for "started ct && [[ -s $T/child.ct && -e $T/hosts/fake2/tmp/plain-sim-2.lock.build ]]" 30
  kill -TERM $(<$T/pid.ct)
  check "TERM: the command and its child (it ignores TERM, its own group) end" wait_for "job_gone ct" 50
  check "TERM: its slot is free" wait_for "/usr/bin/lockf -s -t 0 -k $T/hosts/fake2/tmp/plain-sim-2.lock true" 30
  check "TERM: no lease, build note or ticket left; the job is logged" wait_for "[[ \$(leases fake2)\$(tickets fake2) == 00 && ! -e $T/hosts/fake2/tmp/plain-sim-2.lock.build ]] && logged ct $log2" 30
  # KILL: no trap runs in the client.
  job ck mac1 BG=1
  check "KILL: the job runs" wait_for "started ck && [[ -s $T/child.ck ]]" 30
  kill -KILL $(<$T/pid.ck)
  check "KILL: the command and its child end" wait_for "job_gone ck" 30
  check "KILL: its slot is free, no lease" wait_for "/usr/bin/lockf -s -t 0 -k $T/hosts/fake1/tmp/plain-sim-1.lock true && [[ \$(leases fake1) == 0 ]] && logged ck $log1" 30
  # The connection dies (the client lives).
  job cc mac1 BG=1
  check "cut: the job runs" wait_for "started cc && [[ -s $T/child.cc ]]" 30
  : >$T/cut.fake1
  check "cut: the command and its child end" wait_for "job_gone cc" 30
  check "cut: the client ends, not with 0" wait_for "finished cc && [[ \$(rc_of cc) != 0 ]]" 30
  rm -f $T/cut.fake1
  # This Mac's slots: the same.
  job cx local BG=1
  check "local: the job runs" wait_for "started cx && [[ -s $T/child.cx ]]" 30
  kill -TERM $(<$T/pid.cx)
  check "local: the command and its child end" wait_for "job_gone cx" 30
  check "local: its slot is free" wait_for "/usr/bin/lockf -s -t 0 -k $T/hosts/local/tmp/plain-local.lock true" 30
}
# The heartbeat every second, the grace 6 s.
test_client_silent() {
  export PLAIN_REMOTE_BEAT=1 PLAIN_REMOTE_GRACE=6 PLAIN_REMOTE_KILL=3
  # A silence shorter than the grace: the job lives and ends normally.
  job cs mac1 BG=1
  check "short loss: the job runs" wait_for "started cs && [[ -s $T/child.cs ]]" 30
  # Past the grace from the silence's start: only the heartbeat after it keeps the job.
  : >$T/mute.fake1; sleep 3; rm -f $T/mute.fake1; sleep 5
  check "short loss: the job is still running" eval "kill -0 \$(<$T/cmdpid.cs) 2>/dev/null && ! finished cs"
  go cs
  check "short loss: it ends with 0" wait_for "finished cs && [[ \$(rc_of cs) == 0 ]]" 30
  # A silence longer than the grace: the job ends.
  job cl mac1 BG=1
  check "long loss: the job runs" wait_for "started cl && [[ -s $T/child.cl ]]" 30
  : >$T/mute.fake1
  check "long loss: the command and its child end" wait_for "job_gone cl" 40
  rm -f $T/mute.fake1
}

# PLAIN_REMOTE_WAIT bounds the wait to start, a sync too: a sync that ends past it starts nothing.
# The sync is held until the limit has passed for sure: the job was queued before its sync began.
# A job that reaches its limit before it syncs (a very loaded Mac) ends the same way with its sync
# untested: then a new job with twice the limit.
test_wait_sync() {
  local limit=10 synced_at name
  for name in ws1 ws2 ws3; do
    rm -f $T/stall.pid; : >$T/stall-sync
    go $name
    job $name mac1 PLAIN_REMOTE_SYNC=1 PLAIN_REMOTE_WAIT=$limit
    wait_for "[[ -s $T/stall.pid ]] || finished $name" 120
    [[ -s $T/stall.pid ]] && break
    limit=$(( limit * 2 ))
  done
  check "its sync starts within the limit" eval "[[ -s $T/stall.pid ]]"
  synced_at=$EPOCHSECONDS
  wait_for "(( EPOCHSECONDS > synced_at + limit ))" $(( limit + 5 ))
  rm -f $T/stall-sync
  check "the job ends after its sync" wait_for "finished $name" 60
  check "with 75, not run" eval "[[ \$(rc_of $name) == 75 ]] && ! started $name && grep -q 'not run' $T/out.$name"
}

# A priority mark holds older queue copies off only while its job refreshes it: its time is set
# 2 minutes short of the 3 hours they honor a mark for.
test_mark_age() {
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  job pm mac1 PLAIN_PRIORITY=1
  local m=$T/hosts/fake1/tmp/plain-priority.pm
  check "the waiting priority job has a mark" wait_for "[[ -s $m ]]" 30
  sleep 1.5
  check "older copies honor it (under 3 hours old)" eval "[[ -n \$(find $m -mmin -180) ]]"
  check "for 2 minutes at most (over 177 minutes old)" eval "[[ -z \$(find $m -mmin -177) ]]"
}

# After a command's exit 75 the host has no record either way (its tmp folder was cleaned): the
# job is not run again, and says it may have run.
test_no_evidence() {
  print 75 >$T/exit.ne; : >$T/eat-ran
  go ne
  job ne mac1
  check "the job ends" wait_for "finished ne" 60
  check "it ran exactly once" eval "[[ \$(ran_count ne) == 1 ]]"
  check "it ends with 1 (may have run)" eval "[[ \$(rc_of ne) == 1 ]] && grep -q 'may have' $T/out.ne"
}

# A both-slot job (PLAIN_REMOTE_SLOTS=2) at the front is not passed by later one-slot jobs.
test_two_slots() {
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  go d s
  job d mac1 PLAIN_REMOTE_SLOTS=2
  check "the both-slot job is in line" wait_for "in_line d fake1" 60
  job s mac1
  check "the one-slot job is in line" wait_for "in_line s fake1" 60
  free fake1 plain-sim-1.lock
  sleep 3
  check "a later one-slot job leaves the freed slot to the both-slot job" eval '! started s'
  free fake1 plain-sim-2.lock
  check "both run" wait_for "finished d && finished s" 40
  check "the both-slot job first" before d s
  check "both exit 0" eval "[[ \$(rc_of d) == 0 && \$(rc_of s) == 0 ]]"
}

# This Mac has two slots: two local jobs (from two checkouts) run at once, and both are logged.
test_local_two() {
  job l1 local
  job l2 local DIR=$T/repo2
  check "two local jobs run at the same time" wait_for "started l1 && started l2" 30
  go l1 l2
  check "both exit 0" wait_for "finished l1 && finished l2 && [[ \$(rc_of l1) == 0 && \$(rc_of l2) == 0 ]]" 30
  local log=$T/hosts/local/home/Library/Logs/plain-queue.log
  check "the log names both local slots" eval "[[ \$(cut -f3 $log 2>/dev/null | sort | tr '\n' ' ') == 'local local-2 ' ]]"
}

# A priority waiter killed outright (SIGKILL: no cleanup) leaves its mark; once its ticket runs out
# the other lanes run again (an empty mark, from an older queue copy, would hold them 3 hours).
test_dead_priority() {
  dead_soon
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  go dp n2
  job dp mac1 PLAIN_PRIORITY=1
  check "the priority waiter's mark holds its ticket" wait_for "[[ -s $T/hosts/fake1/tmp/plain-priority.dp ]]" 30
  kill -KILL $(<$T/pid.dp)
  job n2 mac1
  free fake1 plain-sim-1.lock
  # Under the 2 minutes after which older copies take the mark itself for dead.
  check "another lane runs once the dead ticket runs out" within "finished n2 && [[ \$(rc_of n2) == 0 ]]" 90
  check "the killed job never ran" eval '! started dp'
}

# A priority job waiting for its checkout (another of its jobs runs there) keeps no one off this
# Mac's other slot.
test_prio_checkout() {
  job pc1 local
  check "the first job starts" wait_for "started pc1" 30
  job pc2 local PLAIN_PRIORITY=1
  sleep 2
  go ob
  job ob local DIR=$T/repo2
  check "another checkout's job takes the second slot" wait_for "finished ob" 30
  check "the priority job waits for its checkout" eval '! started pc2'
  go pc1 pc2
  check "it runs after" wait_for "finished pc2 && [[ \$(rc_of pc2) == 0 ]]" 30
}

# A job syncing to a host holds no slot meanwhile (a newer job may use the free one), and keeps
# its place: once synced it goes before jobs queued after it.
test_slow_sync() {
  hold fake1 plain-sim-2.lock
  : >$T/stall-sync
  go sy mw
  job sy mac1 PLAIN_REMOTE_SYNC=1
  check "the syncing job has asked the host" wait_for "[[ -s $T/stall.pid ]]" 30
  job nw mac1
  check "a newer job uses the free slot while it syncs" wait_for "started nw" 30
  rm -f $T/stall-sync
  check "the sync ends" wait_for "grep -qs 'rm -rf .claude' $T/ssh.log" 60
  check "the synced job is back in line" wait_for "in_line sy fake1" 60
  job mw mac1
  check "the next job is in line" wait_for "in_line mw fake1" 60
  go nw
  check "all run" wait_for "finished sy && finished nw && finished mw" 60
  check "the synced job before the job queued after it" before sy mw
  check "all exit 0" eval "[[ \$(rc_of sy)\$(rc_of nw)\$(rc_of mw) == 000 ]]"
}

# A waiter stopped while it syncs exits 142 and leaves no ticket or mark anywhere.
test_sync_cancel() {
  hold fake1 plain-sim-2.lock
  hold local plain-local.lock; hold local plain-local-2.lock
  : >$T/stall-sync
  job sc auto:mac1 PLAIN_REMOTE_SYNC=1 PLAIN_PRIORITY=1
  check "it is syncing (the sync hangs)" wait_for "[[ -s $T/stall.pid ]]" 30
  kill -ALRM $(<$T/pid.sc)
  check "it stops with 142, the sync still hanging" wait_for "finished sc && [[ \$(rc_of sc) == 142 ]]" 40
  check "and the sync is stopped" wait_for "! kill -0 \$(<$T/stall.pid) 2>/dev/null" 40
  check "no ticket left" eval "[[ \$(tickets local)\$(tickets fake1)\$(tickets fake2) == 000 ]]"
  check "no mark left" no_marks
  check "it never ran" eval '! started sc'
}

# A signal that comes while a gate is on its way (that gate refreshes the ticket and, for a
# priority job, the mark) ends the job only once the gate has answered: the job's cleanup never
# runs before it, so no ticket or mark comes back after the job ended. Here the job's first gate,
# the one that writes its first mark on the host.
test_signal_gate() {
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  : >$T/stall-gate
  job sg mac1 PLAIN_PRIORITY=1
  check "a waiting job has a ticket" wait_for "[[ \$(tickets fake1) == 1 ]]" 40
  check "its first gate is on its way" wait_for "[[ -s $T/gate.pid ]]" 40
  kill -ALRM $(<$T/pid.sg)
  # A job that ends at once removes its ticket now, while its gate still hangs. Bounded only to give
  # that fault time to show; the fixed queue waits here the whole 3 s.
  within "finished sg || [[ \$(tickets fake1) == 0 ]]" 3
  rm -f $T/stall-gate
  check "it stops with 142" wait_for "finished sg && [[ \$(rc_of sg) == 142 ]]" 80
  check "the gate that was on its way has ended" wait_for "! kill -0 \$(<$T/gate.pid) 2>/dev/null" 80
  check "no ticket left" eval "[[ \$(tickets fake1) == 0 ]]"
  check "no mark left" no_marks
  check "it never ran" eval '! started sg'
}

# Without PLAIN_LOCAL_SLOTS=2 this Mac keeps its one slot.
test_local_one() {
  export PLAIN_LOCAL_SLOTS=1
  job m1 local
  check "the first job starts" wait_for "started m1" 30
  job m2 local DIR=$T/repo2
  sleep 3
  check "a second checkout's job waits for the one slot" eval '! started m2'
  go m1 m2
  check "it runs once the slot is free" wait_for "finished m1 && finished m2 && [[ \$(rc_of m2) == 0 ]]" 30
  local log=$T/hosts/local/home/Library/Logs/plain-queue.log
  check "both ran in slot local" eval "[[ \$(cut -f3 $log 2>/dev/null | tr '\n' ' ') == 'local local ' ]]"
  export PLAIN_LOCAL_SLOTS=2
}

# A test Mac that does not answer never keeps a job from this Mac's free slot, and gets no ticket
# left behind on the others.
test_host_down() {
  : >$T/down.fake2
  go dn
  job dn auto:mac1
  check "the job runs here while a test Mac is down" wait_for "finished dn && [[ \$(rc_of dn) == 0 ]]" 40
  check "in this Mac's slot" grep -q 'ran on local' $T/out.dn
  check "no ticket left on the hosts that answer" eval "[[ \$(tickets local)\$(tickets fake1) == 00 ]]"
}

# Many jobs over every host: each runs exactly once, its exit status (75 too) comes back
# unchanged, and no ticket or mark is left anywhere.
test_once() {
  local n names=(o1 o2 o3 o4 o5 o6 o7 o8 o9)
  print 75 >$T/exit.o3; print 3 >$T/exit.o5
  go $names
  for n in $names; do job $n auto:mac1; done
  check "every job ends" wait_for "finished o1 && finished o2 && finished o3 && finished o4 && finished o5 && finished o6 && finished o7 && finished o8 && finished o9" 120
  local twice=0; for n in $names; do [[ $(ran_count $n) == 1 ]] || twice=1; done
  check "each job ran exactly once" eval "(( ! $twice ))"
  check "a command's own exit 75 passes through" eval "[[ \$(rc_of o3) == 75 ]]"
  check "a command's exit 3 passes through" eval "[[ \$(rc_of o5) == 3 ]]"
  check "the others exit 0" eval "[[ \$(rc_of o1)\$(rc_of o2)\$(rc_of o4)\$(rc_of o6)\$(rc_of o9) == 00000 ]]"
  check "no ticket left on any host" eval "[[ \$(tickets local)\$(tickets fake1)\$(tickets fake2) == 000 ]]"
}

# A job that cannot sync to a host steps out of that host's line for a while, so the jobs behind
# it run; it never runs there unsynced.
test_sync_fail() {
  hold fake1 plain-sim-2.lock
  mkdir -p $T/hosts/fake1/home/plain-lanes/bad; chmod 500 $T/hosts/fake1/home/plain-lanes/bad
  go bad good
  job bad mac1 PLAIN_REMOTE_SYNC=1
  check "the job tries to sync" wait_for "grep -qs 'plain-lanes/bad ' $T/ssh.log" 30
  job good mac1
  check "it says why it waits" wait_for "grep -q 'could not sync to mac1' $T/out.bad" 30
  check "the job behind a failing sync runs" wait_for "started good" 30
  check "the job whose sync fails never runs" eval '! started bad'
  chmod 700 $T/hosts/fake1/home/plain-lanes/bad
}

# A job puts its ticket on every host it may use before it asks any host for a slot.
test_first_ticket() {
  hold local plain-local.lock; hold local plain-local-2.lock
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock; hold fake2 plain-sim-1.lock; hold fake2 plain-sim-2.lock
  job f auto:mac1
  check "it asks every test Mac" wait_for "grep -qs '^fake2 ' $T/ssh.log && grep -qs '^fake1 ' $T/ssh.log" 30
  check "its first word to test Mac 2 is its ticket" eval "grep -m1 '^fake2 ' $T/ssh.log | grep -q 'plain-queue\$2'"
  check "it has a ticket on all three hosts" wait_for "[[ \$(tickets local)\$(tickets fake1)\$(tickets fake2) == 111 ]]" 30
}

# The answer to "did the command run?" after its exit 75 is lost once: the job still runs once.
test_lost_answer() {
  print 75 >$T/exit.e; : >$T/drop-ack
  go e
  job e mac1
  check "the job ends" wait_for "finished e" 80
  check "it ran exactly once" eval "[[ \$(ran_count e) == 1 ]]"
  check "its exit 75 passes through" eval "[[ \$(rc_of e) == 75 ]]"
}

# A stale priority mark of lane b holds the other lanes' older waiters; b's own job is not
# held, and the held waiters' tickets do not keep it waiting.
test_held_lane() {
  touch $T/hosts/fake1/tmp/plain-priority.b
  go h1 h2 b
  job h1 mac1; job h2 mac1
  sleep 2
  job b mac1
  check "the mark's own lane runs" wait_for "started b" 30
  check "the other lanes wait" eval '! started h1 && ! started h2'
  rm -f $T/hosts/fake1/tmp/plain-priority.b
  check "the others run once the mark is gone" wait_for "finished h1 && finished h2" 30
}

# This Mac's slots: one job per checkout at a time; another checkout's job takes the other slot.
test_checkout() {
  job c1 local
  check "the first job starts" wait_for "started c1" 30
  job c2 local
  job c3 local DIR=$T/repo2
  check "another checkout's job runs beside it" wait_for "started c3" 30
  check "the same checkout's next job waits" eval '! started c2'
  go c1 c3
  check "it runs once the first one ends" wait_for "started c2" 30
  go c2
  check "all exit 0" wait_for "finished c1 && finished c2 && finished c3 && [[ \$(rc_of c1)\$(rc_of c2)\$(rc_of c3) == 000 ]]" 30
}

# Old and new waiters together (the hour after an install). The old copy is the queue before
# arrival order with only the test folders added (commit dc4092cd5, the logic of 841c7fd51), or
# PLAIN_REMOTE_OLD=<a copy that honors PLAIN_REMOTE_TMP>; never one without (it would use the real
# /tmp locks). Every job runs exactly once and none waits forever, a new priority job too.
old_commit=dc4092cd577a9e8d6a4fc307a6e3e220822a2194
test_mix() {
  local old=${PLAIN_REMOTE_OLD:-} n
  if [[ -z $old ]] && git -C ${queue:h} cat-file -e ${old_commit}:scripts/lib/plain-remote.zsh 2>/dev/null; then
    old=$T/old-queue.zsh; git -C ${queue:h} show ${old_commit}:scripts/lib/plain-remote.zsh >$old
  fi
  [[ -f $old ]] && grep -q PLAIN_REMOTE_TMP $old || { print "  skip (no older copy that honors PLAIN_REMOTE_TMP)"; return; }
  hold fake1 plain-sim-1.lock; hold fake1 plain-sim-2.lock
  go x1 y1 x2 y2 x3 y3 d p
  job x1 mac1 QUEUE=$old; job y1 mac1; job d mac1 PLAIN_REMOTE_SLOTS=2
  job x2 auto:mac1 QUEUE=$old; job y2 auto:mac1; job x3 mac1 QUEUE=$old; job y3 mac2
  job p mac1 PLAIN_PRIORITY=1
  sleep 2
  free fake1 plain-sim-1.lock; free fake1 plain-sim-2.lock
  check "every job ends" wait_for "finished x1 && finished y1 && finished x2 && finished y2 && finished x3 && finished y3 && finished d && finished p" 180
  local twice=0; for n in x1 y1 x2 y2 x3 y3 d p; do [[ $(ran_count $n) == 1 ]] || twice=1; done
  check "each job ran exactly once" eval "(( ! $twice ))"
  check "all exit 0" eval "[[ \$(rc_of x1)\$(rc_of y1)\$(rc_of x2)\$(rc_of y2)\$(rc_of x3)\$(rc_of y3)\$(rc_of d)\$(rc_of p) == 00000000 ]]"
  check "no ticket left on any host" eval "[[ \$(tickets local)\$(tickets fake1)\$(tickets fake2) == 000 ]]"
}

# A run killed outright (SIGKILL) leaves no process and no folder: a nested run of the chain test,
# killed while it holds a fake lock. PLAIN_REMOTE_TEST_NESTED=<file> nests another copy of this
# test (an older one, to see it fail). The nested run's folder is the new plain-remote-test.*
# folder next to this run's whose owner it is, once it holds a fake lock (mktemp -t on macOS ignores
# TMPDIR; the folders of the tests that run beside this one are never taken for it).
nested_folder() {
  local d
  for d in ${T:h}/plain-remote-test.*(N/); do
    [[ $(cat $d/owner 2>/dev/null) == "$pid "* ]] || continue
    [[ -n $(print -l $d/hold.*(N)) ]] && { print $d; return 0; }
  done
  return 1
}
test_killed_run() {
  local pid left nest="" script=${PLAIN_REMOTE_TEST_NESTED:-$self}
  ( exec zsh $script chain ) >$T/out.nested 2>&1 &
  pid=$!; pids+=($pid)
  if wait_for 'nest=$(nested_folder)' 60; then ok "the nested run holds a fake lock"
  else bad "the nested run holds a fake lock"; tail -5 $T/out.nested; kill -KILL $pid 2>/dev/null; return; fi
  kill -KILL $pid 2>/dev/null
  check "no process of the killed run is left" wait_for "! pgrep -f \"$nest/\" >/dev/null" 30
  check "nor its folder" wait_for "[[ ! -e $nest ]]" 30
  # Whatever an older copy left (a red run) ends here, by pid, and its folder goes: everything
  # naming the nested run's own fresh mktemp folder, which nothing else names.
  for left in $(pgrep -f "$nest/"); do kill -CONT $left; kill -KILL $left; done 2>/dev/null
  [[ -d $nest ]] && { chmod -R u+w $nest; rm -rf $nest; } 2>/dev/null
}

# The Linux test box (host linux): a job runs here in the worktree with PLAIN_ON_LINUX=1 and the
# box's ssh host, one at a time; when the box does not answer, the same command goes to a test Mac
# at once, without PLAIN_ON_LINUX.
test_linux() {
  mkdir -p $T/hosts/fakelinux/home/plain-linux-sim/bin $T/hosts/fakelinux/tmp
  print '#!/bin/sh' >$T/hosts/fakelinux/home/plain-linux-sim/bin/x86sim
  chmod +x $T/hosts/fakelinux/home/plain-linux-sim/bin/x86sim
  export PLAIN_LINUX_HOST=fakelinux PLAIN_LINUX_FALLBACK=mac1
  job x1 linux PRE="echo \"\$PLAIN_ON_LINUX \$PLAIN_LINUX_HOST\" >$T/env.x1"
  check "a linux job starts" wait_for "started x1" 20
  job x2 linux
  sleep 3
  check "a second linux job waits for the first" eval "! started x2"
  go x1
  check "the first ends" wait_for "finished x1 && [[ \$(rc_of x1) == 0 ]]" 20
  check "it ran with PLAIN_ON_LINUX=1 and the box's host" eval "[[ \"\$(cat $T/env.x1)\" == '1 fakelinux' ]]"
  go x2
  check "then the second runs" wait_for "finished x2 && [[ \$(rc_of x2) == 0 ]]" 40
  check "each ran exactly once" eval "[[ \$(ran_count x1)\$(ran_count x2) == 11 ]]"
  # The command's own 75 comes back as 75 and the job does not run again.
  print 75 >$T/exit.x4; go x4
  job x4 linux
  check "a command's own exit 75 passes through" wait_for "finished x4 && [[ \$(rc_of x4) == 75 ]]" 40
  check "and it ran once" eval "[[ \$(ran_count x4) == 1 ]]"
  # With three slots: one simulator job, two builds beside it; a timing waits for all of them.
  export PLAIN_LINUX_SLOTS=3
  job y1 linux; job y2 linux PLAIN_REMOTE_KIND=build; job y3 linux PLAIN_REMOTE_KIND=build
  check "a simulator job and two builds run at once" wait_for "started y1 && started y2 && started y3" 30
  job y4 linux PLAIN_REMOTE_KIND=build; job y5 linux
  sleep 3
  check "a third build and a second simulator job wait" eval "! started y4 && ! started y5"
  go y1
  check "the simulator slot goes to the simulator job" wait_for "started y5" 40
  check "and never to a build" eval "! started y4"
  go y2
  check "a build slot goes to the build" wait_for "started y4" 40
  job y6 linux PLAIN_REMOTE_SLOTS=2
  go y3; go y5
  sleep 3
  check "a timing waits for the last build" eval "! started y6"
  go y4
  check "then it has the box" wait_for "started y6" 60
  job y7 linux PLAIN_REMOTE_KIND=build
  sleep 3
  check "nothing starts beside a timing" eval "! started y7"
  go y6; go y7
  check "the build runs after it" wait_for "finished y7 && [[ \$(rc_of y7) == 0 ]]" 40
  check "each of them ran once" eval "[[ \$(ran_count y1)\$(ran_count y2)\$(ran_count y3)\$(ran_count y4)\$(ran_count y5)\$(ran_count y6)\$(ran_count y7) == 1111111 ]]"
  unset PLAIN_LINUX_SLOTS
  : >$T/down.fakelinux
  go x3
  local t3=$EPOCHSECONDS
  job x3 linux PRE="echo \"\${PLAIN_ON_LINUX:-none}\" >$T/env.x3" PLAIN_ON_LINUX=1
  check "a job for an away box ends" wait_for "finished x3 && [[ \$(rc_of x3) == 0 ]]" 60
  check "it went to the test Mac within 30 s" eval "(( EPOCHSECONDS - t3 < 30 ))"
  check "it says the box is away" grep -q "Linux box is away" $T/out.x3
  check "it ran on the fallback test Mac" grep -q "mac1 slot" $T/out.x3
  check "without PLAIN_ON_LINUX, even when the caller had it" eval "[[ \"\$(cat $T/env.x3)\" == none ]]"
  check "in the same lane" grep -q "x3" $T/hosts/fake1/home/plain-lanes/.queue.log
  rm -f $T/down.fakelinux
  unset PLAIN_LINUX_HOST PLAIN_LINUX_FALLBACK
}

# GitHub's Macs (host actions), with a stand-in for GitHub: a bare repository as origin and a `gh`
# that keeps each run in $T/gh/<id>, runs its command here as the hosted Mac would, and answers
# scripts/ci.sh's calls (its jq too). While $T/gh/away exists no Mac starts; $T/gh/left is what
# the hour still has in API calls. Every call is logged (gh/calls).
actions_setup() {
  rm -rf $T/origin.git $T/lane $T/gh; mkdir -p $T/gh $T/lane/scripts/lib
  git init -q --bare $T/origin.git; git -C $T/lane init -q -b work
  cp ${queue:h}/../ci.sh $T/lane/scripts/; cp ${queue:h}/common.zsh $T/lane/scripts/lib/
  print build >$T/lane/.gitignore
  git -C $T/lane add -A; git -C $T/lane -c user.name=t -c user.email=t@t commit -qm x
  git -C $T/lane remote add origin $T/origin.git
  cat >$T/bin/gh <<EOF
#!/bin/zsh
G=$T/gh
print -r -- "\$*" >>\$G/calls
if [[ \$1 == run ]]; then [[ -e \$G/\$3/exit ]] && cp \$G/\$3/{exit,output.log} \$7/; exit; fi
at=\${2#*/actions/}; shift 2; q=. m=GET; typeset -A f
while (( \$# )); do case \$1 in --paginate) shift; continue ;; -q) q=\$2 ;; -X) m=\$2 ;; -f|-F) f[\${2%%=*}]=\${2#*=} ;; esac; shift 2; done
state() { [[ -e \$1/result ]] && print completed || { [[ -e \$1/started ]] && print in_progress || print queued; }; }
case \$m:\$at in
  GET:rate_limit) print "{\"resources\":{\"core\":{\"remaining\":\$(cat \$G/left 2>/dev/null || print 5000)}}}" ;;
  POST:*/dispatches)
    id=\$\$ r=\$G/\$\$; mkdir \$r; print -r -- \${f[ref]} >\$r/branch; date +%s >\$r/made
    git --git-dir=$T/origin.git rev-parse \${f[ref]} >\$r/sha
    ( while [[ -e \$G/away && ! -e $T/stop && ! -e \$r/result ]]; do sleep 0.1; done
      [[ -e \$r/result ]] && exit; : >\$r/started
      /bin/sh -c "\${f[inputs[command]]}" >\$r/output.log 2>&1 & p=\$!; print \$p >\$r/pid; wait \$p; c=\$?
      [[ -e \$r/result ]] && exit; print \$c >\$r/exit
      (( c )) && print failure >\$r/result || print success >\$r/result ) </dev/null >/dev/null 2>&1 &!
    [[ -e \$G/lose ]] && { rm \$G/lose; exit 1; }; print "{\"workflow_run_id\":\$id}" ;;
  GET:workflows/*)
    for r in \$G/<->(N/); do print "{\"id\":\${r:t},\"head_branch\":\"\$(<\$r/branch)\",\"head_sha\":\"\$(<\$r/sha)\",\"status\":\"\$(state \$r)\",\"conclusion\":\"\$(cat \$r/result 2>/dev/null)\",\"created_at\":\"\$(date -u -r \$(<\$r/made) +%Y-%m-%dT%H:%M:%SZ)\"}"
    done | jq -s '{workflow_runs: .}' ;;
  GET:runs\?*) for r in \$G/<->(N/); do [[ \$at == *head_sha=\$(<\$r/sha) ]] && print "{\"id\":\${r:t}}"; done | jq -s '{workflow_runs: .}' ;;
  GET:runs/*/jobs) r=\$G/\${\${at#runs/}%/jobs}; print "{\"jobs\":[{\"id\":1,\"status\":\"\$(state \$r)\",\"conclusion\":\"\$(cat \$r/result 2>/dev/null)\"}]}" ;;
  POST:runs/*/force-cancel) r=\$G/\${\${at#runs/}%/*}; print cancelled >\$r/result; [[ -e \$r/pid ]] && kill \$(<\$r/pid) 2>/dev/null; print '{}' ;;
  DELETE:runs/*) r=\$G/\${at#runs/}; [[ -e \$r/result ]] || exit 1; rm -rf \$r; print '{}' ;;
  *) exit 1 ;;
esac | jq -r "\$q"
EOF
  chmod +x $T/bin/gh
  # The job's login shell may put Homebrew's real gh first (path_helper): never that one here.
  print "path=($T/bin \$path)" >$T/hosts/local/home/.zprofile
  export PLAIN_ACTIONS_UNIT=0.02
}
gh_runs() { local r=($T/gh/<->(N/)); print ${#r}; }
gh_branch() { git --git-dir=$T/origin.git rev-parse -q --verify refs/heads/ci/queue/$1 >/dev/null; }
test_actions() {
  actions_setup
  local log=$T/hosts/local/home/Library/Logs/plain-queue.log r
  # Two slots, one job per lane: the rest wait here, with nothing on GitHub.
  export PLAIN_ACTIONS_SLOTS=2 PLAIN_ACTIONS_DENY="kept"
  job a actions DIR=$T/lane PRE="echo said-a"
  check "a job runs" wait_for "started a" 30
  job a+2 actions DIR=$T/lane
  sleep 2
  job b actions DIR=$T/lane
  check "another lane's job takes the second slot, past the lane that waits for itself" wait_for "started b" 30
  job c actions DIR=$T/lane
  sleep 2
  job p actions DIR=$T/lane PLAIN_PRIORITY=1
  sleep 3
  check "the others wait with nothing on GitHub" eval "[[ \$(gh_runs) == 2 ]] && ! gh_branch c && ! gh_branch p && ! started a+2"
  print 7 >$T/exit.b
  go b p
  check "a failure comes back with its exit status" wait_for "finished b && [[ \$(rc_of b) == 7 ]]" 30
  check "its run and branch are kept" eval "[[ \$(gh_runs) -ge 2 ]] && gh_branch b"
  check "the priority job goes first" wait_for "finished p && [[ \$(rc_of p) == 0 ]] && before p c" 30
  go a a+2 c
  check "all end with 0" wait_for "finished a && finished a+2 && finished c && [[ \$(rc_of a)\$(rc_of a+2)\$(rc_of c) == 000 ]]" 60
  check "the output comes back" grep -qx said-a $T/out.a
  check "passed runs and their branches are gone" eval "[[ \$(gh_runs) == 1 ]] && ! gh_branch a && ! gh_branch c && ! gh_branch p"
  check "one line a job in this Mac's log" eval "[[ \$(cut -f2,9 $log | sort | uniq -c | tr -s ' \t\n' ' ') == ' 4 actions 0 1 actions 7 ' ]]"
  print 75 >$T/exit.e; go e
  job e actions DIR=$T/lane
  check "a command's own 75 passes through" wait_for "finished e && [[ \$(rc_of e) == 75 ]]" 30
  # A client killed outright: its run and branch go, and the slot.
  job k actions DIR=$T/lane PLAIN_REMOTE_BEAT=1
  check "a job to kill runs" wait_for "started k" 30
  kill -KILL $(<$T/pid.k)
  check "KILL: its run is cancelled and deleted, its branch gone" wait_for "! gh_branch k && [[ \$(gh_runs) == 2 ]]" 40
  # What nobody took back: a run still going and an old failure, of lanes with no job.
  for r in 1 2; do mkdir $T/gh/$r; print ci/queue/dead$r >$T/gh/$r/branch; git -C $T/lane push -q origin HEAD:refs/heads/ci/queue/dead$r
    git -C $T/lane rev-parse HEAD >$T/gh/$r/sha; date +%s >$T/gh/$r/made; done
  : >$T/gh/1/started
  print failure >$T/gh/2/result; print $(( EPOCHSECONDS - 3 * 86400 )) >$T/gh/2/made
  go s; job s actions DIR=$T/lane
  check "the next job clears what dead clients left" wait_for "finished s && [[ \$(rc_of s) == 0 && \$(cat $T/gh/1/result) == cancelled && ! -e $T/gh/2 ]] && ! gh_branch dead1 && ! gh_branch dead2" 30
  check "and keeps new failures" eval "gh_branch b && gh_branch e"
  # GitHub starts the job but its answer is lost: the run is found, and ends as any other.
  : >$T/gh/lose; go z; job z actions DIR=$T/lane
  check "a lost answer to the start loses no run" wait_for "finished z && [[ \$(rc_of z) == 0 && ! -e $T/gh/lose && \$(ran_count z) == 1 ]] && ! gh_branch z" 30
  # The commit is the one the job was queued with, and a name from local.env never goes up.
  export PLAIN_ACTIONS_SLOTS=1
  job q actions DIR=$T/lane; check "a job holds the one slot" wait_for "started q" 30
  go h; job h actions DIR=$T/lane; sleep 2
  print "ssh fake2.example" >$T/lane/note; git -C $T/lane add note; git -C $T/lane -c user.name=t -c user.email=t@t commit -qm y
  mkdir -p $T/lane/scripts; print 'PLAIN_BUILD_HOSTS="mac1=me@fake2.example"' >$T/lane/scripts/local.env; print scripts/local.env >>$T/lane/.git/info/exclude
  go q
  check "a commit made while it waits stays here" wait_for "finished h && [[ \$(rc_of h) == 0 ]]" 30
  job g actions DIR=$T/lane
  check "a commit that names a test machine is refused" wait_for "finished g && [[ \$(rc_of g) == 2 ]] && ! gh_branch g && ! started g" 30
  rm $T/lane/scripts/local.env; git -C $T/lane reset -q --hard HEAD~1; export PLAIN_ACTIONS_SLOTS=2
  # Nothing ran: 75.
  : >$T/gh/away
  job w actions DIR=$T/lane PLAIN_ACTIONS_UNIT=0.004
  check "no Mac in time: 75, and nothing left on GitHub" wait_for "finished w && [[ \$(rc_of w) == 75 ]] && ! gh_branch w" 60
  rm -f $T/gh/away; print 999 >$T/gh/left; : >$T/gh/calls
  job l actions DIR=$T/lane
  check "few API calls left: 75, after that one question" wait_for "finished l && [[ \$(rc_of l) == 75 ]] && grep -q '999 GitHub API calls' $T/out.l && [[ \$(wc -l <$T/gh/calls) -eq 1 ]]" 30
  # Lanes that are not for GitHub.
  : >$T/gh/calls
  job my-Private-x actions DIR=$T/lane; job kept actions DIR=$T/lane; job o actions DIR=$T/repo
  git -C $T/lane checkout -qb private-y; job y actions DIR=$T/lane
  check "a lane kept off GitHub is refused, by lane or branch" wait_for "finished my-Private-x && finished kept && finished y && [[ \$(rc_of my-Private-x)\$(rc_of kept)\$(rc_of y) == 222 ]]" 30
  check "with a neutral message" eval "[[ \$(sort -u $T/out.my-Private-x $T/out.kept $T/out.y) == 'plain-remote: this lane runs on the test Macs only' ]]"
  check "a checkout without the actions host is told so" wait_for "finished o && [[ \$(rc_of o) == 2 ]] && grep -q 'merge dev first' $T/out.o" 30
  check "and GitHub is never asked" eval "[[ ! -s $T/gh/calls ]]"
  check "no ticket is left" eval "[[ \$(tickets local) == 0 ]]"
  unset PLAIN_ACTIONS_SLOTS PLAIN_ACTIONS_DENY PLAIN_ACTIONS_UNIT
}

# While the owner uses this Mac an auto: job goes to a test Mac, though a slot here is free; local
# and fold jobs still run here. An idle limit no idle time reaches stands in for the owner.
test_owner_here() {
  go o1 o2 o3 o4
  job o1 auto:mac1 PLAIN_OWNER_IDLE=999999999
  check "an auto: job ends" wait_for "finished o1 && [[ \$(rc_of o1) == 0 ]]" 60
  check "it ran on a test Mac" grep -q "ran on mac" $T/out.o1
  check "it left no ticket here" eval "[[ \$(tickets local) == 0 ]]"
  job o2 auto:mac1 PLAIN_OWNER_IDLE=0
  check "with nobody at this Mac it runs here" wait_for "finished o2 && grep -q 'ran on local' $T/out.o2" 60
  job o3 auto:fold PLAIN_OWNER_IDLE=999999999 PLAIN_FOLD_HOSTS=
  check "a fold job still runs here" wait_for "finished o3 && [[ \$(rc_of o3) == 0 ]] && grep -q 'ran on local' $T/out.o3" 60
  job o4 local PLAIN_OWNER_IDLE=999999999
  check "a local job still runs here" wait_for "finished o4 && [[ \$(rc_of o4) == 0 ]]" 60
}

# PLAIN_LOCAL_SLOTS=0 in the main checkout's local.env closes this Mac, though a job's environment says 2.
test_local_closed() {
  local env=$T/repo/scripts/local.env shut="plain-remote: this Mac is closed, use auto:mac1"
  mkdir -p $T/repo/scripts
  # Running, and waiting (for the checkout, which the first job holds), when it closes.
  job r1 local; check "a job runs here" wait_for "started r1" 30
  job w1 local; check "another waits here" wait_for "co_line w1" 30
  job w2 auto:fold PLAIN_FOLD_HOSTS=mac2 PLAIN_PRIORITY=1; go w2
  check "a fold job goes to its test Mac meanwhile" wait_for "finished w2 && grep -q 'ran on mac2' $T/out.w2" 60
  print PLAIN_LOCAL_SLOTS=0 >$env
  check "closed: the waiting one ends with 75, and says why" wait_for "finished w1 && [[ \$(rc_of w1) == 75 ]] && grep -qxF '$shut' $T/out.w1" 30
  check "closed: the running one goes on" eval "! finished r1"
  go r1; check "closed: and ends with 0" wait_for "finished r1 && [[ \$(rc_of r1) == 0 ]]" 30
  go c1 c2 c3 c4 c5 c6
  job c1 local; check "closed: a new local job ends at once with 75 and one line" wait_for "finished c1 && [[ \$(rc_of c1) == 75 && \"\$(<$T/out.c1)\" == '$shut' ]]" 30
  job c2 auto:mac1 PLAIN_PRIORITY=1; job c3 fold PLAIN_FOLD_HOSTS=mac2; job c4 fold PLAIN_FOLD_HOSTS=
  check "closed: auto: goes to a test Mac" wait_for "finished c2 && [[ \$(rc_of c2) == 0 ]] && grep -q 'mac1 slot' $T/out.c2" 60
  check "closed: so does fold" wait_for "finished c3 && [[ \$(rc_of c3) == 0 ]] && grep -q 'mac2 slot' $T/out.c3" 60
  check "closed: fold with no test Mac ends with 75" wait_for "finished c4 && [[ \$(rc_of c4) == 75 ]] && grep -qxF '$shut' $T/out.c4" 30
  check "closed: none of them ran here, and no ticket or mark is left" eval "! started w1 && ! started c1 && ! started c4 && [[ \$(tickets local) == 0 ]] && no_marks && ! co_line w1"
  rm $env
  job c5 local PLAIN_LOCAL_SLOTS=0; check "0 in the environment closes it too" wait_for "finished c5 && [[ \$(rc_of c5) == 75 ]]" 30
  job c6 local; check "open again: a job runs here" wait_for "finished c6 && [[ \$(rc_of c6) == 0 ]]" 30
}

# The phone jobs. phone_env <test id> <Duo id> [<phone host>] writes the main checkout's local.env.
phone_env() {
  export PLAIN_REPO=$T/main; mkdir -p $PLAIN_REPO/scripts
  print -l "PLAIN_DEVICE=$1   # the test iPhone" "PLAIN_DUO_DEVICE=$2" ${3:+PLAIN_PHONE_HOST=$3} >$PLAIN_REPO/scripts/local.env
}
phone_free() { /usr/bin/lockf -s -t 0 -k $T/hosts/$1/tmp/plain-device.lock true; }
agents() { local a=($T/agents/*(N)); print ${#a}; }
phone_waits() { local f=($T/hosts/$2/tmp/plain-device.lock.line/*.$1(N)); (( ${#f} )); }
# Nothing of a phone job is left on host $1: agent, files, phone, ticket (the phone's line too), lease.
phone_clean() {
  local left=($T/agents/*(N) $T/hosts/$1/tmp/plain-desk.*(N) $T/hosts/$1/tmp/plain-device.lock.line/*(N))
  (( ! ${#left} )) && phone_free $1 && [[ $(tickets $1)$(leases $1) == 00 ]]
}
test_phone() {
  local show='PRE=print -r -- "$PLAIN_ON_DEVICE $PLAIN_PHONE $PLAIN_DEVICE [${PLAIN_PHONE_HOST:-}] $PWD" >'$T/env.
  # Not set: here, in the worktree, no agent. An empty one in the environment wins over local.env.
  phone_env test-1 duo-1
  job d1 device ${show}d1; check "not set: it runs" wait_for "started d1" 30
  check "not set: it holds the phone here" eval "! phone_free local && phone_free fake2"
  go d1; check "not set: it ends" wait_for "finished d1 && [[ \$(rc_of d1) == 0 ]]" 30
  check "not set: in the worktree, on the test phone" eval "[[ \"\$(<$T/env.d1)\" == '1 test test-1 [] $T/repo' ]]"
  phone_env test-1 duo-1 mac2
  go d2; job d2 device ${show}d2 PLAIN_PHONE_HOST=
  check "set to nothing in the environment: here too" wait_for "finished d2 && [[ \"\$(<$T/env.d2)\" == '1 test test-1 [] $T/repo' ]]" 30
  check "and no agent ran" eval "[[ ! -e $T/agents.log ]]"
  # Refused, set or not: the Duo's id, an id missing, a host that is no test Mac.
  go r1 r2 r3 r4 u1
  phone_env duo-1 duo-1; job r1 device; wait_for "finished r1" 30
  phone_env duo-1 duo-1 mac2; job r2 device
  check "the Duo's id is refused, set or not" wait_for "finished r2 && [[ \$(rc_of r1)\$(rc_of r2) == 22 ]] && grep -q \"owner's Duo\" $T/out.r1 && grep -q \"owner's Duo\" $T/out.r2" 30
  phone_env test-1 "" mac2; job r3 device; wait_for "finished r3" 30
  phone_env test-1 duo-1 mac2/other; job r4 device
  check "so are a missing id and an unknown host" wait_for "finished r4 && [[ \$(rc_of r3)\$(rc_of r4) == 22 ]]" 30
  check "none of them ran" eval "! grep -q start:r $T/events"
  phone_env test-1 duo-1 "'mac2'"; job u1 duo ${show}u1
  check "the duo host stays here" wait_for "finished u1 && [[ \"\$(<$T/env.u1)\" == '1 duo duo-1 [] $T/repo' && ! -e $T/agents.log ]]" 30
  # Set: on the test Mac, in its desktop session, in a build place, holding the phone.
  export PLAIN_SIM_SLOTS="mac2=1"
  job h1 device ${show}h1; check "set: it runs" wait_for "started h1" 30
  check "set: one agent, and the phone held there, not here" eval "[[ \$(agents) == 1 ]] && ! phone_free fake2 && phone_free local"
  go h1; check "set: it ends" wait_for "finished h1 && [[ \$(rc_of h1) == 0 ]]" 30
  check "set: there, on the test phone, with the host's alias" eval "[[ \"\$(<$T/env.h1)\" == '1 test test-1 [mac2] $T/hosts/fake2/home' ]]"
  check "set: in the build-only place" eval "[[ \$(cut -f1-3 $T/hosts/fake2/home/plain-lanes/.queue.log | tr '\t' ' ') == 'h1 mac2 2' ]]"
  check "set: nothing is left" phone_clean fake2
  # The output comes as it is written, in order, and the command's status is the job's.
  local s
  for s in 3 75 143; do
    print $s >$T/exit.x$s; go x$s; job x$s device "PRE=echo one; echo two >&2; echo three"
    check "exit $s passes through" wait_for "finished x$s && [[ \$(rc_of x$s) == $s ]]" 30
  done
  check "with its output in order" eval "[[ \$(grep -xE 'one|two|three' $T/out.x3 | tr '\n' ' ') == 'one two three ' ]]"
  check "each ran once" eval "[[ \$(ran_count x3)\$(ran_count x75)\$(ran_count x143) == 111 ]]"
  : >$T/logged-out; go lo; job lo device
  check "nobody logged in: it says so, and never runs" wait_for "finished lo && [[ \$(rc_of lo) == 1 ]] && grep -q 'no desktop session' $T/out.lo && ! started lo" 30
  rm -f $T/logged-out
}
# One phone job at a time, in arrival order, on a Mac with two places; the one that waits for the
# phone keeps no other job from the second place.
test_phone_turns() {
  phone_env test-1 duo-1 mac1
  job p1 device; check "the first runs" wait_for "started p1" 30
  job p2 device; check "the second waits for the phone" wait_for "phone_waits p2 fake1" 30
  job p3 device; check "so does the third" wait_for "phone_waits p3 fake1" 30
  go o; job o mac1
  check "another job takes the free place meanwhile" wait_for "finished o && [[ \$(rc_of o) == 0 ]] && ! started p2" 30
  kill -TERM $(<$T/pid.p3)
  check "a phone job withdrawn while it waits leaves no ticket" wait_for "finished p3 && ! phone_waits p3 fake1" 60
  go p1 p2
  check "the second runs after the first" wait_for "finished p1 && finished p2 && [[ \$(rc_of p1)\$(rc_of p2) == 00 ]]" 60
  check "never both at once" eval "[[ \$(grep -xE '(start|end):p[12]' $T/events | tr '\n' ' ') == 'start:p1 end:p1 start:p2 end:p2 ' ]]"
  check "the withdrawn one never ran" eval "! started p3"
  check "nothing is left" wait_for "phone_clean fake1" 30
}
# A phone job withdrawn while it runs: the agent, its command (a child that ignores TERM too), its
# files, the phone and the place all go, however the client or the job's own shell ends.
test_phone_gone() {
  export PLAIN_REMOTE_BEAT=1 PLAIN_REMOTE_KILL=6
  phone_env test-1 duo-1 mac1
  local how name d
  for how in TERM KILL cut; do
    name=g$how
    job $name device BG=2; check "$how: the job runs" wait_for "started $name && [[ -s $T/child.$name ]]" 30
    if [[ $how == cut ]]; then : >$T/cut.fake1; else kill -$how $(<$T/pid.$name); fi
    check "$how: its command and child end" wait_for "job_gone $name" 60
    check "$how: no agent, file, lock, ticket or lease is left" wait_for "phone_clean fake1" 60
    check "$how: the place is free" wait_for "/usr/bin/lockf -s -t 0 -k $T/hosts/fake1/tmp/plain-sim-2.lock true" 30
    rm -f $T/cut.fake1
  done
  # The shell that waits for the agent is killed outright: the agent ends its command and itself.
  job gd device BG=2; check "desk killed: the job runs" wait_for "started gd && [[ -s $T/child.gd ]]" 30
  d=($T/hosts/fake1/tmp/plain-desk.*(N)); kill -KILL $(<$d[1]/desk)
  # A process just ended answers until its parent has seen it: 2 s, far less than the 6 its agent has.
  check "desk killed: the phone is free only once its command and child end" eval 'until phone_free fake1; do sleep 0.1; done; within "job_gone gd" 2'
  check "desk killed: the agent removes itself and its files" wait_for "phone_clean fake1" 60
  # The agent killed outright: the job ends, not with 0.
  job ga device BG=2; check "agent killed: the job runs" wait_for "started ga && [[ -s $T/child.ga ]]" 30
  d=($T/hosts/fake1/tmp/plain-desk.*(N)); kill -KILL $(<$d[1]/pid)
  check "agent killed: the job says so" wait_for "finished ga && [[ \$(rc_of ga) == 1 ]] && grep -q 'ended without a result' $T/out.ga" 60
  check "agent killed: its command and child end" wait_for "job_gone ga && phone_clean fake1" 30
  # Files of a job that died with everything around it go with the next one.
  mkdir $T/hosts/fake1/tmp/plain-desk.dead; go gn; job gn device
  check "a dead job's files go with the next one" wait_for "finished gn && [[ \$(rc_of gn) == 0 ]] && phone_clean fake1" 30
}
# What a phone job wrote comes home: the verdict while it still runs, the rest at its end, after a
# pass, a failure and a phone away. The TestFlight gate (phone-gate.zsh) reads it as from this Mac.
test_phone_home() {
  export PLAIN_REMOTE_BEAT=1
  phone_env test-1 duo-1 mac2
  mkdir -p $T/repo/build/r1; print old >$T/repo/build/r1/verdict
  job v1 device 'PRE=print -r -- "t pass x=1" >$PLAIN_REMOTE_OUT/verdict; mkdir $PLAIN_REMOTE_OUT/deep; print more >$PLAIN_REMOTE_OUT/deep/log; until [ -e '$T/go.more' ] || [ -e '$T/stop' ]; do sleep 0.1; done' PLAIN_REMOTE_OUT=build/r1
  check "the job runs" wait_for "started v1" 30
  check "an older verdict is gone" eval "[[ ! -e $T/repo/build/r1/verdict ]]"
  go v1
  check "the verdict is home while the job runs" wait_for "[[ \$(cat $T/repo/build/r1/verdict 2>/dev/null) == 't pass x=1' ]] && ! finished v1" 60
  go more
  check "the rest comes at its end" wait_for "finished v1 && [[ \$(rc_of v1) == 0 && \$(<$T/repo/build/r1/deep/log) == more ]]" 60
  check "and goes from the test Mac" eval "[[ -z \$(find $T/hosts/fake2/home/plain-lanes/v1/build/device-out -type f) ]]"
  go n1; job n1 device
  check "with no folder asked for, it says where the files are" wait_for "finished n1 && grep -q 'stays on mac2' $T/out.n1" 30
  # A run that goes on after its verdict never writes over a newer one's folder.
  job w1 device 'PRE=print w1 >$PLAIN_REMOTE_OUT/verdict; print w1 >$PLAIN_REMOTE_OUT/late' PLAIN_REMOTE_OUT=build/r2
  check "the older run runs" wait_for "started w1" 30
  job w2 device 'PRE=print w2 >$PLAIN_REMOTE_OUT/verdict' PLAIN_REMOTE_OUT=build/r2
  check "the newer one waits" wait_for "phone_waits w2 fake2" 30
  go w1; check "the older one ends" wait_for "finished w1" 60
  check "its results stay there, and it says so" eval "[[ ! -e $T/repo/build/r2/verdict && ! -e $T/repo/build/r2/late ]] && grep -q 'not all home' $T/out.w1"
  go w2; check "the newer one's verdict is there" wait_for "finished w2 && [[ \$(<$T/repo/build/r2/verdict) == w2 ]]" 60
  # The connection goes while the job runs: what it wrote until it was stopped still comes home, whole.
  export PLAIN_REMOTE_KILL=6
  job c1 device "PRE=true" BG=1 PLAIN_REMOTE_OUT=build/r3
  check "the job runs, its connection goes" wait_for "started c1 && [[ -s $T/child.c1 ]]" 30
  local there=($T/hosts/fake2/home/plain-lanes/c1/build/device-out/*(N)); print part >$there[1]/part
  : >$T/cut.fake2
  check "what it wrote comes home, and goes there" wait_for "finished c1 && [[ \$(rc_of c1) != 0 && \$(<$T/repo/build/r3/part) == part && ! -e $there[1] ]]" 60
  rm -f $T/cut.fake2
  # The gate through the installed queue.
  mkdir -p $HOME/.claude/scripts $T/hosts/fake2/home/scripts; cp $queue $HOME/.claude/scripts/plain-remote.zsh
  print -r -- '#!/bin/zsh
read -r code words <$HOME/say
print -r -- "$4 $words" >$2/verdict; print evidence >$2/evidence.txt; exit $code' >$T/hosts/fake2/home/scripts/phone-check.sh
  chmod +x $T/hosts/fake2/home/scripts/phone-check.sh
  source ${self:h}/phone-gate.zsh
  local say want
  for say want in "0 pass motion=600" "0 PASS motion=600" "1 fail 1 of 4 failed" "1 FAIL 1 of 4 failed" "3 away the phone is locked" "0 NOT RUN: the phone is locked"; do
    print -r -- $say >$T/hosts/fake2/home/say
    ( cd $T/repo; unset PHONE_GATE_PID; PLAIN_PHONE_GATE_MAX=120
      phone_gate_start build/gate lane; phone_gate_wait; r=$?; wait $PHONE_GATE_PID; print "gate:$r job:$?" ) >$T/out.gate 2>&1
    check "the gate hears \"$say\" from the test Mac" eval "grep -qF -- '${want#* }' $T/out.gate && grep -qx 'gate:${want%% *} job:${say%% *}' $T/out.gate && [[ \$(<$T/repo/build/gate/evidence.txt) == evidence ]]"
    rm -rf $T/repo/build/gate
  done
}

# Every job in a slot has a temp folder of its own, gone whichever way the job ends. tmps <host>: the
# folders there now. What is not ours, and a folder whose job may still live, stays.
tmps() { local d=($T/hosts/$1/tmp/T/pjob<->(N/) $T/hosts/$1/tmp/C/pjob<->(N/) $T/hosts/$1/tmp/T/pjob*.job(N)); print ${#d}; }
test_own_tmp() {
  export PLAIN_REMOTE_BEAT=1 PLAIN_REMOTE_KILL=3
  local t1=$T/hosts/fake1/tmp/T c1=$T/hosts/fake1/tmp/C how name h d g real
  # The command sees it by both names; what it leaves goes, a read-only folder and the cache one too.
  local leave='PRE=print -r -- "$TMPDIR $DIRHELPER_USER_DIR_SUFFIX" >'$T'/env.$PLAIN_T; mkdir -p $TMPDIR/ro/in ${TMPDIR%/T/*}/C/$DIRHELPER_USER_DIR_SUFFIX; print x >$TMPDIR/ro/in/f; chmod 500 $TMPDIR/ro/in $TMPDIR/ro'
  print 7 >$T/exit.f1; print 75 >$T/exit.f2; go p1 f1 f2 l1
  job p1 mac1 "${leave//\$PLAIN_T/p1}"; job f1 mac1 "${leave//\$PLAIN_T/f1}"; job f2 mac1 "${leave//\$PLAIN_T/f2}"; job l1 local "${leave//\$PLAIN_T/l1}"
  check "pass, failure, exit 75 and this Mac: the statuses come back" wait_for "finished p1 && finished f1 && finished f2 && finished l1 && [[ \$(rc_of p1)\$(rc_of f1)\$(rc_of f2)\$(rc_of l1) == 07750 ]]" 60
  check "the command has the folder as TMPDIR and as the system's suffix" eval "[[ \"\$(<$T/env.p1)\" == $t1/pjob<->/\ pjob<-> && \"\$(<$T/env.l1)\" == $T/hosts/local/tmp/T/pjob<->/\ pjob<-> ]]"
  check "nothing of it is left" eval "[[ \$(tmps fake1)\$(tmps local) == 00 ]]"
  # Room for a socket named by a UUID (36) in 104 bytes, its end included, with a five-digit pid.
  real=$(getconf DARWIN_USER_TEMP_DIR)
  check "the path is short" eval "(( ${#real} + 10 + 36 < 104 ))"
  # Stopped: withdrawn, its client killed, its connection cut, and on this Mac.
  for how in TERM KILL cut local; do
    name=s$how h=fake1; [[ $how == local ]] && h=local
    job $name ${${(M)h:#local}:-mac1} BG=2; check "$how: the job runs in its folder" wait_for "started $name && [[ -s $T/child.$name && \$(tmps $h) == 2 ]]" 30
    d=($T/hosts/$h/tmp/T/pjob<->(N/)); mkdir $d[1]/left
    case $how in cut) : >$T/cut.fake1 ;; local) kill -TERM $(<$T/pid.$name) ;; *) kill -$how $(<$T/pid.$name) ;; esac
    check "$how: the folder goes with the job" wait_for "job_gone $name && [[ \$(tmps $h) == 0 ]]" 60
    rm -f $T/cut.fake1
  done
  # The job's own shell told to stop: the command ends first, then the folder goes.
  job st mac1 BG=1; check "shell stopped: the job runs" wait_for "started st && [[ -s $T/child.st && \$(tmps fake1) == 2 ]]" 30
  d=($t1/pjob<->(N/)); kill -TERM ${d[1]##*/pjob}
  check "shell stopped: the folder goes" wait_for "finished st && job_gone st && [[ \$(tmps fake1) == 0 ]]" 60
  # The job's own shell killed outright: its folder goes with the next job, once its command is gone.
  # What has no note of ours, a live job's (a day old too) and one with no command noted yet stay.
  job sk mac1 BG=1; check "shell killed: the job runs" wait_for "started sk && [[ -s $T/child.sk && \$(tmps fake1) == 2 ]]" 30
  d=($t1/pjob<->(N/)); d=${d[1]##*/pjob}
  mkdir -p $c1/pjob$d $t1/pjob$$ $t1/pjob999998 $t1/pjob999997 $t1/plain-x; ln -s $t1/plain-x $t1/pjob999996
  print plain-job - >$t1/pjob999997.job; print plain-job - >$t1/pjob999996.job; print plain-job 999999 >$t1/pjob$$.job; mkdir $t1/pjob999995
  # Not notes of ours: other words, and a link to one.
  mkdir $t1/pjob999994 $t1/pjob999993; print hello there >$t1/pjob999994.job; print plain-job 999999 >$t1/other; ln -s $t1/other $t1/pjob999993.job
  perl -e 'setpgrp(0, 0); sleep 300' & g=$!; print $g >$T/child.g; print plain-job $g >$t1/pjob999995.job
  touch -t $(date -v-1d +%Y%m%d%H%M.%S) $t1/*(N) $c1/*(N); touch $t1/pjob999997.job
  kill -KILL $d
  check "shell killed: the command ends" wait_for "finished sk && job_gone sk" 60
  go n1; job n1 mac1; wait_for "finished n1" 60
  check "a folder whose command lives without its shell stays" eval "[[ -d $t1/pjob999995 ]]"
  kill $g; wait $g 2>/dev/null
  go n2; job n2 mac1; wait_for "finished n2" 60
  check "then its folders and note go with the next job" eval "[[ ! -e $t1/pjob$d && ! -e $c1/pjob$d && ! -e $t1/pjob$d.job && ! -e $t1/pjob999995 ]]"
  check "a live job's and a fresh one with no command stay, and what is not ours" eval "[[ -d $t1/pjob$$ && -d $t1/pjob999997 && -d $t1/pjob999998 && -d $t1/pjob999994 && -d $t1/pjob999993 && -d $t1/plain-x && -L $t1/pjob999996 ]]"
  # A phone job keeps the temp folder of the desktop session.
  phone_env test-1 duo-1 mac1
  go ph; job ph device 'PRE=print -r -- "[$DIRHELPER_USER_DIR_SUFFIX]" >'$T/env.ph
  check "a phone job has none" wait_for "finished ph && [[ \$(rc_of ph) == 0 && \"\$(<$T/env.ph)\" == '[]' ]]" 60
}

all=(chain owner_here first_ticket tickets signal_gate priority dead_priority two_slots held_lane local_two local_one checkout prio_checkout host_down sync_fail slow_sync sync_cancel lost_answer no_evidence lost_record undercount late_older late_older_whole checkout_order sim_cap sim_cap_old stale_build_note withdrawn build_backfill build_local no_sim_here client_gone client_silent wait_sync late_put hung_host stopped_waiter debris mark_age mix once killed_run linux actions phone phone_turns phone_gone phone_home own_tmp local_closed)
(( $# )) && all=(${(u)@})
at_once=${PLAIN_REMOTE_TEST_JOBS:-12}
[[ $at_once == <1-> ]] || { print -u2 "PLAIN_REMOTE_TEST_JOBS is a whole number"; exit 2; }
if (( ${#all} == 1 || at_once == 1 )); then
  for t in $all; do
    print "plain-remote test: $t"
    current=$t
    test_$t
    reset_hosts
  done
else
  # Each test in a run of its own, the longest first. Its output is printed whole when it ends.
  typeset -A running
  long=(own_tmp actions phone_gone client_gone client_silent wait_sync linux)
  todo=(${(@)long:*all} ${(@)all:|long})
  while (( ${#todo} + ${#running} )); do
    while (( ${#todo} && ${#running} < at_once )); do
      PLAIN_REMOTE_TEST_PARENT="$$ $owner_start" zsh $self $todo[1] >$T/result.$todo[1] 2>&1 &
      p=$!; t=$todo[1]; running[$t]=$p; pids+=($p); shift todo
    done
    for t in ${(k)running}; do
      kill -0 $running[$t] 2>/dev/null && continue
      p=$running[$t]; wait $p; r=$?
      unset "running[$t]"; pids=(${pids:#$p})
      # Its summary line counts its checks. Without one the run died: a failure of its own.
      last=$(grep '^plain-remote tests: ' $T/result.$t | tail -1)
      if [[ $last =~ '^plain-remote tests: ([0-9]+)/([0-9]+) checks passed' ]]; then
        (( checks += match[2], fails += match[2] - match[1] ))
        grep -v '^plain-remote tests: ' $T/result.$t
        (( r == 0 || match[1] < match[2] )) || bad "$t ended with $r"
      else cat $T/result.$t; bad "$t ran to its end (exit $r)"; fi
    done
    sleep 0.2
  done
fi
print "plain-remote tests: $(( checks - fails ))/$checks checks passed in ${#all} tests"
(( fails == 0 ))
