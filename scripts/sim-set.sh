#!/bin/zsh
# Inspect and manage this Mac's simulator sets (scripts/lib/sim.zsh).
#
#   scripts/sim-set.sh --list           show this Mac's sets: set, name, udid, state, primed
#   scripts/sim-set.sh --sets <n>       write "sets": <n> (1..8) to the pin file
#   scripts/sim-set.sh --cleanup-old    delete legacy plain-* simulators (refuses while jobs run)
#   scripts/sim-set.sh --help           show this help
set -euo pipefail
SELF=${0:A}
source "${0:A:h}/lib/common.zsh"
source "${0:A:h}/lib/sim.zsh"

usage() { sed -n '2,7p' "$SELF" | sed 's/^# \{0,1\}//'; }

cmd_list() {
  local pin_json sets devices_json runtimes_json lines
  pin_json=$(_sim_set_pin_read) || exit 1
  sets=$(_sim_set_pin_sets) || exit 1
  print "sets: $sets ($SIM_SET_PIN)"
  if [[ -z $pin_json ]]; then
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
  ' <<<"$pin_json") || exit 1
  if [[ -z $lines ]]; then
    print "(no simulators pinned yet)"
    return 0
  fi
  devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
    print -u2 "sim-set: failed to list simulators"
    exit 1
  }
  jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
    print -u2 "sim-set: invalid simulator list"
    exit 1
  }
  runtimes_json=$(with_timeout 30 xcrun simctl list runtimes -j) || {
    print -u2 "sim-set: failed to list runtimes"
    exit 1
  }
  jq -e '.runtimes | type == "array"' <<<"$runtimes_json" >/dev/null || {
    print -u2 "sim-set: invalid runtimes list"
    exit 1
  }
  printf '%-4s %-28s %-36s %-12s %s\n' "SET" "NAME" "UDID" "STATE" "PRIMED"
  local s type udid info runtime name state avail primed clean_rc devdir
  while IFS=$'\x1f' read -r s type udid; do
    [[ -n $udid ]] || continue
    info=$(jq -r --arg u "$udid" '
      [.devices | to_entries[] | .key as $rt | .value[] | select(.udid == $u)
       | [$rt, (.name // ""), (.state // ""), (.isAvailable | tostring)] | join("\u001f")][0] // empty
    ' <<<"$devices_json") || exit 1
    if [[ -n $info ]]; then
      IFS=$'\x1f' read -r runtime name state avail <<<"$info"
      [[ -n $name ]] || name="${type##*.}"
      [[ $avail == true ]] || state="Unavailable"
    else
      runtime=""
      name="${type##*.}"
      state="Missing"
    fi
    devdir=$SIM_SET_DEVICES/$udid
    if [[ ! -e $devdir/plain-clean && ! -L $devdir/plain-clean && ! -e $devdir/plain-clean-ready && ! -L $devdir/plain-clean-ready ]]; then
      primed=no
    elif [[ -z $runtime ]]; then
      primed=stale
    else
      clean_rc=0
      _sim_set_clean_ok "$udid" "$runtime" "$runtimes_json" || clean_rc=$?
      if (( clean_rc == 0 )); then
        primed=yes
      elif (( clean_rc == 2 )); then
        print -u2 "sim-set: failed to check clean copy for $name ($udid)"
        exit 1
      else
        primed=stale
      fi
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
  local sim_lib="${SELF:h}/lib/sim.zsh"
  local body
  body=$(cat <<'EOF'
set -euo pipefail
sim_lib=$1
source "$sim_lib"

maint_fd=""
{ : >>"$SIM_SET_MAINT_LOCK"; } 2>/dev/null || {
  print -u2 "sim-set: cannot create $SIM_SET_MAINT_LOCK"
  exit 1
}
rc=0
zsystem flock -t 1 -f maint_fd "$SIM_SET_MAINT_LOCK" 2>/dev/null || rc=$?
if (( rc == 2 )); then
  print -u2 "sim-set: refusing --cleanup-old: maintenance lock is held ($SIM_SET_MAINT_LOCK)"
  exit 1
elif (( rc != 0 )); then
  print -u2 "sim-set: --cleanup-old: failed to lock $SIM_SET_MAINT_LOCK (status $rc)"
  exit 1
fi

typeset -aU set_locks=(/tmp/plain-simset-1.lock /tmp/plain-simset-2.lock)
typeset -a existing_locks=(/tmp/plain-simset-[0-9]*.lock(N))
sets=$(_sim_set_pin_sets) || exit 1
if [[ -n ${PLAIN_SIM_SETS:-} ]]; then
  if [[ ! $PLAIN_SIM_SETS =~ '^[1-9][0-9]*$' ]] || (( PLAIN_SIM_SETS > SIM_SET_MAX )); then
    print -u2 "sim-set: refusing --cleanup-old: PLAIN_SIM_SETS must be an integer 1..$SIM_SET_MAX: $PLAIN_SIM_SETS"
    exit 1
  fi
  if (( PLAIN_SIM_SETS > sets )); then
    sets=$PLAIN_SIM_SETS
  fi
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

typeset -a held_fds=()
for lock in $set_locks; do
  { : >>"$lock"; } 2>/dev/null || {
    print -u2 "sim-set: cannot create $lock"
    exit 1
  }
  fd=""
  rc=0
  zsystem flock -t 1 -f fd "$lock" 2>/dev/null || rc=$?
  if (( rc == 2 )); then
    print -u2 "sim-set: refusing --cleanup-old: simulator set lock is held ($lock)"
    exit 1
  elif (( rc != 0 )); then
    print -u2 "sim-set: --cleanup-old: failed to lock $lock (status $rc)"
    exit 1
  fi
  held_fds+=("$fd")
done

devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
  print -u2 "sim-set: refusing --cleanup-old: failed to list simulators"
  exit 1
}
jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
  print -u2 "sim-set: refusing --cleanup-old: invalid simulator list"
  exit 1
}
not_shutdown=$(jq -r '
  [.devices[][]
   | select((.name | type == "string" and startswith("plain-")) and .state != "Shutdown")
   | "\(.name) (\(.udid // "unknown"), state: \(if (.state | type == "string" and length > 0) then .state else "unknown" end))"]
  | join(", ")
' <<<"$devices_json") || exit 1
if [[ -n $not_shutdown ]]; then
  print -u2 "sim-set: refusing --cleanup-old: plain-* simulator is not Shutdown: $not_shutdown"
  exit 1
fi

victims=$(jq -r '
  .devices[][] | select((.name | type == "string" and startswith("plain-")) and .state == "Shutdown") | [.udid, .name] | join("\u001f")
' <<<"$devices_json") || exit 1
if [[ -z $victims ]]; then
  exit 0
fi
while IFS=$'\x1f' read -r udid name; do
  [[ -n $udid && $name == plain-* ]] || continue
  with_timeout 60 xcrun simctl delete "$udid" || exit 1
  print -r -- "$name"
done <<<"$victims"
EOF
)
  local -a cmd=(zsh -c "$body" cleanup "$sim_lib")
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

case "${1:-}" in
  --list)
    (( $# == 1 )) || { usage >&2; exit 2; }
    cmd_list
    ;;
  --sets)
    (( $# == 2 )) || { print -u2 "sim-set.sh: --sets requires an integer 1..$SIM_SET_MAX"; exit 2; }
    sim_set_set_count "$2"
    ;;
  --cleanup-old)
    (( $# == 1 )) || { usage >&2; exit 2; }
    cmd_cleanup_old
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
