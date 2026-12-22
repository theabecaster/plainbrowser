# Sourced by scripts that run builds and tests on a test Mac instead of this one (after
# lib/common.zsh, which sets ROOT). docs/development.md, "Test Macs".
#
# The host comes from PLAIN_TEST_HOST (the environment, or the gitignored scripts/local.env): a
# test Mac's alias from PLAIN_BUILD_HOSTS (mac1, mac2) or an ssh host name, never written in the
# repo. Each checkout gets its own lane on the host,
# ~/plain-lanes/<lane> (PLAIN_LANE, default this checkout's folder name), and every command runs
# under one of the host's two job slots (/tmp/plain-sim-1.lock, /tmp/plain-sim-2.lock), taken by
# the one queue implementation, scripts/lib/plain-remote.zsh.

# The default test host, or nothing.
remote_default_host() {
  if [[ -z ${PLAIN_TEST_HOST:-} && -f $ROOT/scripts/local.env ]]; then
    (source $ROOT/scripts/local.env; print -r -- ${PLAIN_TEST_HOST:-})
  else
    print -r -- ${PLAIN_TEST_HOST:-}
  fi
}

# The test Macs (PLAIN_BUILD_HOSTS, through the queue): "<alias> <ssh host>" per line, in the
# order jobs prefer them. Fails with a message when none are set.
build_hosts() {
  (cd $ROOT && zsh $ROOT/scripts/lib/plain-remote.zsh --hosts)
}

# <name>, an alias or an ssh host name -> "<alias> <ssh host>"; fails when it is no test Mac.
build_host() {
  (cd $ROOT && zsh $ROOT/scripts/lib/plain-remote.zsh --resolve $1)
}

# The ssh host for <name>: the test Mac it names, or <name> itself.
host_ssh() {
  local r
  r=$(build_host $1 2>/dev/null) && print -r -- ${r#* } || print -r -- $1
}

remote_lane() {
  local lane=${PLAIN_LANE:-${ROOT:t}}
  [[ $lane =~ '^[A-Za-z0-9._-]+$' ]] || { print -u2 "PLAIN_LANE must be letters, digits, . _ -"; return 1; }
  print -r -- $lane
}

# Runs <command> in the lane on <host> through the shared job queue, scripts/lib/plain-remote.zsh
# (the same file sessions call as ~/.claude/scripts/plain-remote.zsh): it syncs this checkout's
# sources to <host>:~/plain-lanes/<lane> (build output stays there between jobs), waits for one of
# the host's two job slots and the other lanes' priority marks, and logs the job. Returns the
# command's exit status.
remote_run() {
  local host=$1 lane=$2 cmd=$3
  (cd $ROOT && zsh $(queue_script) $host $lane $cmd)
}
# The installed queue, ~/.claude/scripts/plain-remote.zsh, the one every lane runs whatever its
# checkout holds (a new queue holds for every lane once installed); else this checkout's copy.
queue_script() {
  if [[ -f $HOME/.claude/scripts/plain-remote.zsh ]]; then print -r -- $HOME/.claude/scripts/plain-remote.zsh
  else print -r -- $ROOT/scripts/lib/plain-remote.zsh; fi
}

# Runs <command> on this Mac (the owner's) in the checkout, in its slot shared by every lane
# (/tmp/plain-local.lock; a second, /tmp/plain-local-2.lock, with PLAIN_LOCAL_SLOTS=2), nice'd,
# through the same queue, in arrival order. `wait` waits for a slot; `try` returns 75 at once when none is free for it. Clean up after the job: shut down its simulators and remove build output.
local_slot_run() {
  local mode=$1 cmd=$2 lane
  lane=$(remote_lane) || return 2
  (cd $ROOT && PLAIN_REMOTE_TRY=$([[ $mode == try ]] && print 1 || print 0) zsh $(queue_script) local $lane $cmd)
}

# Copies <path> from the lane to <dest> here; extra arguments go to rsync.
remote_pull() {
  local host=$1 lane=$2 src=$3 dest=$4
  shift 4
  rsync -az "$@" "$(host_ssh $host):plain-lanes/$lane/$src" "$dest"
}

# Removes the lane from the host. Set simulators stay on the host (scripts shut them down; never delete them).
remote_clean() {
  ssh $(host_ssh $1) "rm -rf ~/plain-lanes/$2"
}
