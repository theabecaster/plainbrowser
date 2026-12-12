#!/bin/zsh
# Inspect and manage this Mac's simulator sets (scripts/lib/sim.zsh).
#
#   scripts/sim-set.sh --list           show this Mac's sets: set, name, udid, state, primed
#   scripts/sim-set.sh --sets <n>       write "sets": <n> to the pin file
#   scripts/sim-set.sh --cleanup-old    delete legacy plain-* simulators (refuses while jobs run)
#   scripts/sim-set.sh --help           show this help
set -euo pipefail
SELF=${0:A}
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"

usage() { sed -n '2,7p' "$SELF" | sed 's/^# \{0,1\}//'; }

cmd_list() {
  local sets devices_json lines
  sets=$(_sim_set_pin_sets)
  print "sets: $sets ($SIM_SET_PIN)"
  if [[ ! -f $SIM_SET_PIN ]]; then
    print "(no simulators pinned yet)"
    return 0
  fi
  lines=$(jq -r '
    to_entries
    | map(select(.key != "sets" and (.value | type == "object")))
    | sort_by(.key | try tonumber catch 999999)
    | .[] | .key as $s
    | .value | to_entries | sort_by(.key)[]
    | [$s, .key, .value] | join("\u001f")
  ' "$SIM_SET_PIN")
  if [[ -z $lines ]]; then
    print "(no simulators pinned yet)"
    return 0
  fi
  devices_json=$(xcrun simctl list devices -j)
  printf '%-4s %-28s %-36s %-12s %s\n' "SET" "NAME" "UDID" "STATE" "PRIMED"
  local s type udid info name state avail primed
  while IFS=$'\x1f' read -r s type udid; do
    [[ -n $udid ]] || continue
    info=$(jq -r --arg u "$udid" '
      [.devices[][] | select(.udid == $u) | [(.name // ""), (.state // ""), (.isAvailable | tostring)] | join("\u001f")][0] // empty
    ' <<<"$devices_json")
    if [[ -n $info ]]; then
      IFS=$'\x1f' read -r name state avail <<<"$info"
      [[ -n $name ]] || name="${type##*.}"
      [[ $avail == true ]] || state="Unavailable"
    else
      name="${type##*.}"
      state="Missing"
    fi
    if [[ -f "$SIM_SET_DEVICES/$udid/plain-clean-ready" ]]; then
      primed=yes
    else
      primed=no
    fi
    printf '%-4s %-28s %-36s %-12s %s\n' "$s" "$name" "$udid" "$state" "$primed"
  done <<<"$lines"
}

cmd_cleanup_old() {
  local qtmp=${PLAIN_REMOTE_TMP:-/tmp}
  mkdir -p "$qtmp" 2>/dev/null || {
    print -u2 "sim-set: refusing --cleanup-old: cannot create queue lock dir ($qtmp)"
    exit 1
  }
  local -a locks=(
    "$qtmp/plain-sim-1.lock"
    "$qtmp/plain-sim-2.lock"
    "$qtmp/plain-local.lock"
    "$qtmp/plain-local-2.lock"
  )
  local -a cmd=(zsh "$SELF" --cleanup-old-locked)
  local lock
  for lock in "${(@Oa)locks}"; do
    cmd=(zsh -c '
      lock=$1; shift
      rc=0
      /usr/bin/lockf -s -t 0 -k "$lock" "$@" || rc=$?
      if (( rc == 75 )); then
        print -u2 "sim-set: refusing --cleanup-old: queue slot lock is held ($lock)"
        exit 1
      fi
      exit $rc
    ' cleanup-lock "$lock" "${cmd[@]}")
  done
  "${cmd[@]}"
}

cmd_cleanup_old_locked() {
  local qtmp=${PLAIN_REMOTE_TMP:-/tmp}
  local -a queue_locks=(
    "$qtmp/plain-sim-1.lock"
    "$qtmp/plain-sim-2.lock"
    "$qtmp/plain-local.lock"
    "$qtmp/plain-local-2.lock"
  )
  local lock probe_rc
  for lock in "${queue_locks[@]}"; do
    probe_rc=0
    /usr/bin/lockf -s -t 0 -k "$lock" true || probe_rc=$?
    if (( probe_rc != 75 )); then
      print -u2 "sim-set: refusing --cleanup-old: queue slot lock is not held ($lock)"
      exit 1
    fi
  done

  local maint_fd=""
  { [[ -e $SIM_SET_MAINT_LOCK ]] || : >>"$SIM_SET_MAINT_LOCK"; } 2>/dev/null || {
    print -u2 "sim-set: refusing --cleanup-old: cannot create maintenance lock ($SIM_SET_MAINT_LOCK)"
    exit 1
  }
  if ! zsystem flock -t 0 -f maint_fd "$SIM_SET_MAINT_LOCK" 2>/dev/null; then
    print -u2 "sim-set: refusing --cleanup-old: maintenance lock is held ($SIM_SET_MAINT_LOCK)"
    exit 1
  fi

  local -aU set_locks=(/tmp/plain-simset-1.lock /tmp/plain-simset-2.lock)
  local -a existing_locks=(/tmp/plain-simset-[0-9]*.lock(N))
  local sets max_set n fd
  sets=$(_sim_set_pin_sets)
  if [[ ${PLAIN_SIM_SETS:-} =~ '^[1-9][0-9]*$' ]] && (( PLAIN_SIM_SETS > sets )); then
    sets=$PLAIN_SIM_SETS
  fi
  max_set=$sets
  if (( ${#existing_locks} > max_set )); then
    max_set=${#existing_locks}
  fi
  for (( n = 1; n <= max_set; n++ )); do
    set_locks+=("/tmp/plain-simset-$n.lock")
  done
  for lock in $existing_locks; do
    set_locks+=("$lock")
  done

  local -a held_fds=()
  for lock in $set_locks; do
    { [[ -e $lock ]] || : >>"$lock"; } 2>/dev/null || {
      print -u2 "sim-set: refusing --cleanup-old: cannot create set lock ($lock)"
      exit 1
    }
    if ! zsystem flock -t 0 -f fd "$lock" 2>/dev/null; then
      print -u2 "sim-set: refusing --cleanup-old: simulator set lock is held ($lock)"
      exit 1
    fi
    held_fds+=("$fd")
  done

  local devices_json booted victims udid name
  devices_json=$(xcrun simctl list devices -j) || exit 1
  booted=$(jq -r '
    [.devices[][] | select((.name | startswith("plain-")) and (.state == "Booted" or .state == "Booting" or .state == "Shutting Down")) | "\(.name) (\(.udid))"]
    | join(", ")
  ' <<<"$devices_json")
  if [[ -n $booted ]]; then
    print -u2 "sim-set: refusing --cleanup-old: plain-* simulator is Booted: $booted"
    exit 1
  fi

  victims=$(jq -r '
    .devices[][] | select(.name | startswith("plain-")) | [.udid, .name] | join("\u001f")
  ' <<<"$devices_json")
  if [[ -z $victims ]]; then
    return 0
  fi
  while IFS=$'\x1f' read -r udid name; do
    [[ -n $udid && $name == plain-* ]] || continue
    xcrun simctl delete "$udid" || exit 1
    print -r -- "$name"
  done <<<"$victims"
}

case "${1:-}" in
  --list)
    (( $# == 1 )) || { usage >&2; exit 2; }
    cmd_list
    ;;
  --sets)
    (( $# == 2 )) || { print -u2 "sim-set.sh: --sets requires a positive integer"; exit 2; }
    sim_set_set_count "$2"
    ;;
  --cleanup-old)
    (( $# == 1 )) || { usage >&2; exit 2; }
    cmd_cleanup_old
    ;;
  --cleanup-old-locked)
    (( $# == 1 )) || { usage >&2; exit 2; }
    cmd_cleanup_old_locked
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
