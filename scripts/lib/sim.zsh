# Sourced by the scripts that run simulators (test.sh, matrix.sh, perf-gate.sh, perf-ab.sh,
# store-shots.sh, nearby-pair.sh, sim-set.sh).
#
# Every Mac keeps one fixed, plainly named set of simulators per test slot ("iPhone 17",
# "iPhone Duo", ...; set n > 1 appends " (<n>)"). Set 1 adopts Xcode's stock devices when their
# name, device type and runtime match, and creates any missing device on first use. Pinned UDIDs
# and the set count live in ~/Library/Developer/plain-sim-set.json (written atomically under
# /tmp/plain-simset-pin.lock).
#
# A job claims a whole set with sim_set_claim, which holds an exclusive zsystem flock (without
# -e, so the kernel frees it the moment the shell exits or is killed) on
# /tmp/plain-simset-<n>.lock. Before booting a device, sim_set_reset restores its data/ from a
# saved clean copy (plain-clean/) via APFS clone (cp -cR): the same primed post-setup state and
# per-job isolation as the old template clones, with stable UDIDs and no extra simulators. The
# clean copy is primed once per runtime build (skipped for erase when under 25 GB free; restore
# itself is an APFS clone and needs no free space). Prime or restore failure also falls back to
# erase. Default set count is 2. On claim, any device of the set left booted by an earlier job is
# shut down; jobs shut down every device they used on exit and put its clean copy back, which gives
# the space back at once (sim_set_release_devices), and never delete simulators. A device put back so
# carries a mark (_sim_set_clean_mark) and is not reset again by the next job.
#
# Overrides: PLAIN_SIM_SET=<n> (claim only set n), PLAIN_SIM_SETS=<n> (override set count),
# PLAIN_SIM_RESET=restore|erase (default restore). docs/development.md, "Simulators".
#
# Quiet daemons (measured 2026-12-06): before saving the clean copy, sim_set_prime disables the
# background daemons below in launchd (`launchctl disable`, kept across boots and restores). A
# booted simulator otherwise runs Apple Intelligence, Siri, Fitness and photo analysis work at
# 40-75% CPU each, which loads a shared test Mac and every other lane's job on it. Plain and its
# tests use none of them. It also turns off the wallpaper (poster) extensions, which the 27.2
# runtime keeps relaunching (about 3 cores per booted simulator: 178 CPU-seconds per minute of an
# idle booted simulator before, 8 after). Apple Intelligence is fixed by -PlainAIAvailability in
# isolated runs and the summaries are scripted; Spotlight, App Intents (siriactionsd),
# translation, the keyboard, the model catalog and PosterBoard itself stay on.
zmodload zsh/system
zmodload zsh/datetime 2>/dev/null || true

SIM_QUIET_LABELS=(
  com.apple.intelligenceflowd com.apple.intelligenceplatformd com.apple.intelligencecontextd
  com.apple.intelligencetasksd com.apple.generativeexperiencesd com.apple.GenerativeFunctions.agentstored
  com.apple.knowledgeconstructiond com.apple.proactiveeventtrackerd
  com.apple.assistantd com.apple.assistant_service com.apple.assistant_cdmd com.apple.siriinferenced
  com.apple.siriknowledged com.apple.sirittsd com.apple.siri.context.service com.apple.siri.acousticsignature
  com.apple.corespeechd com.apple.speechmaintenanced com.apple.voicebankingd com.apple.callintelligenced
  com.apple.fitnessintelligenced com.apple.fitnesscoachingd com.apple.healthappd
  com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.mediaanalysisd.service
  com.apple.spotlightknowledged com.apple.spotlightknowledged.updater
  com.apple.triald com.apple.amsengagementd
)

SIM_SET_DEVICES=$HOME/Library/Developer/CoreSimulator/Devices
SIM_SET_PIN=$HOME/Library/Developer/plain-sim-set.json
SIM_SET_PIN_LOCK=/tmp/plain-simset-pin.lock
SIM_SET_MAINT_LOCK=/tmp/plain-simset-maint.lock
SIM_SET_MAX=8
unset SIM_SET SIM_SET_FD SIM_SET_USED SIM_SET_RUNTIMES SIM_SET_EXTRA_FDS _SIM_SET_SHUTDOWN_FAILED
typeset -g SIM_SET="" SIM_SET_FD="" _SIM_SET_SHUTDOWN_FAILED=0
typeset -ga SIM_SET_USED=()
typeset -gA SIM_SET_EXTRA_FDS=() SIM_SET_RUNTIMES=()
typeset -g +x SIM_SET SIM_SET_FD SIM_SET_USED SIM_SET_RUNTIMES SIM_SET_EXTRA_FDS _SIM_SET_SHUTDOWN_FAILED

# The udid of the simulator with this exact name, or nothing.
sim_udid() {
  local json
  json=$(with_timeout 30 xcrun simctl list devices -j) || return 1
  jq -r --arg n "$1" '[.devices[][] | select(.name == $n)][0].udid // empty' <<<"$json"
}

# Runs a command with a time limit (seconds). macOS has no `timeout`; the alarm survives exec.
with_timeout() {
  local secs=$1; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' $secs "$@"
}

# Runs <command...> with stdout and stderr truncated into <log file>. Checks every 15 s; if the
# log's mtime is older than <idle seconds>, logs the stall, stops that pid (TERM, 30 s, KILL),
# and returns 124. Otherwise returns the command's exit status.
xcb_idle_guard() {
  setopt localoptions localtraps
  # Keep the backgrounded command at normal priority (zsh BG_NICE lowers it by 5).
  unsetopt bgnice
  if (( $# < 3 )) || [[ ! $1 =~ '^[1-9][0-9]*$' ]] || [[ -z $2 || -z $3 ]]; then
    print -u2 "usage: xcb_idle_guard <idle seconds> <log file> <command...>"
    return 2
  fi
  local idle=$1 log=$2
  shift 2

  _xcb_idle_stop() {
    local target=$1 now stop_deadline
    kill -TERM "$target" 2>/dev/null || true
    now=${EPOCHSECONDS:-$(date +%s)}
    stop_deadline=$(( now + 30 ))
    while kill -0 "$target" 2>/dev/null; do
      now=${EPOCHSECONDS:-$(date +%s)}
      if (( now >= stop_deadline )); then
        kill -KILL "$target" 2>/dev/null || true
        break
      fi
      sleep 1 || true
    done
    wait "$target" 2>/dev/null || true
  }

  : >"$log" || return 1
  local start=${EPOCHSECONDS:-$(date +%s)}
  local pid="" sig_rc=""
  _xcb_idle_trap() {
    if [[ -n $pid ]]; then
      trap '' TERM INT HUP
      _xcb_idle_stop "$pid"
      exit "${sig_rc:-$1}"
    fi
    : ${sig_rc:=$1}
  }
  trap '_xcb_idle_trap 143' TERM
  trap '_xcb_idle_trap 130' INT
  trap '_xcb_idle_trap 129' HUP

  "$@" >"$log" 2>&1 &
  pid=$!
  if [[ -n $sig_rc ]]; then
    trap '' TERM INT HUP
    _xcb_idle_stop "$pid"
    exit "$sig_rc"
  fi

  local last_check=$start last_mtime=$start now mtime age msg rc=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1 || true
    kill -0 "$pid" 2>/dev/null || break
    now=${EPOCHSECONDS:-$(date +%s)}
    (( now - last_check >= 15 )) || continue
    last_check=$now
    mtime=$(stat -f %m "$log" 2>/dev/null) || continue
    [[ $mtime =~ '^[0-9]+$' ]] || continue
    last_mtime=$mtime
    age=$(( now - last_mtime ))
    if (( age >= idle )); then
      msg="xcb_idle_guard: no output for $age s; stopping $pid"
      print -r -- "$msg" >>"$log" 2>/dev/null || true
      print -u2 -r -- "$msg"
      _xcb_idle_stop "$pid"
      return 124
    fi
  done

  wait "$pid" || rc=$?
  return $rc
}

# Boots <udid> and waits until it has finished booting (at most 10 minutes).
sim_boot() {
  with_timeout 60 xcrun simctl boot "$1" 2>/dev/null || true
  with_timeout 600 xcrun simctl bootstatus "$1" >/dev/null
}

# --- Pin file helpers ---

# Pin file schema: an object; optional "sets" is an integer 1..8; every other key is a
# set-number string "1".."8" mapping non-empty strings to UDID-shaped strings.
SIM_SET_PIN_SCHEMA='
  (type == "object")
  and ((has("sets") | not)
       or (.sets | type == "number" and . >= 1 and . <= 8 and floor == . and (tostring | test("\\A[1-8]\\z"))))
  and ([to_entries[] | select(.key != "sets")]
       | all(
           (.key | test("\\A[1-8]\\z"))
           and (.value | type == "object")
           and (.value | to_entries | all(
                 (.key | length > 0)
                 and (.value | type == "string" and test("\\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\\z"))
               ))
         ))
'

# Prints the pin file's compact JSON object if it exists and matches SIM_SET_PIN_SCHEMA, prints
# nothing (returns 0) if no pin file exists yet, and prints an error and returns 1 otherwise.
_sim_set_pin_read() {
  [[ -e $SIM_SET_PIN || -L $SIM_SET_PIN ]] || return 0
  local raw parsed rc=0
  if ! raw=$(cat -- "$SIM_SET_PIN"); then
    print -u2 "sim-set: failed to read pin file ($SIM_SET_PIN)"
    return 1
  fi
  if [[ -z ${raw//[[:space:]]/} ]]; then
    print -u2 "sim-set: invalid pin file ($SIM_SET_PIN): empty"
    return 1
  fi
  parsed=$(jq -s -e -c "if length == 1 and (.[0] | ($SIM_SET_PIN_SCHEMA)) then .[0] else false end" <<<"$raw" 2>&1) || rc=$?
  if (( rc != 0 )) || [[ $parsed != \{*\} ]]; then
    print -u2 "sim-set: invalid or unreadable pin file ($SIM_SET_PIN)"
    return 1
  fi
  print -r -- "$parsed"
}

_sim_set_pin_sets() {
  local pin_json n
  pin_json=$(_sim_set_pin_read) || return 1
  if [[ -z $pin_json ]]; then
    print -r -- 2
    return 0
  fi
  n=$(jq -r 'if has("sets") then (.sets | tostring) else "2" end' <<<"$pin_json") || {
    print -u2 "sim-set: failed to read set count from pin file ($SIM_SET_PIN)"
    return 1
  }
  [[ $n =~ '^[1-8]$' ]] || {
    print -u2 "sim-set: invalid sets value in pin file ($SIM_SET_PIN): $n"
    return 1
  }
  print -r -- "$n"
}

_sim_set_pin_get() {
  local pin_json
  pin_json=$(_sim_set_pin_read) || return 1
  [[ -n $pin_json ]] || return 0
  jq -r --arg s "$1" --arg t "$2" '
    if (.[$s] == null) then empty
    elif (.[$s] | type == "object") then
      if (.[$s][$t] == null) then empty
      elif (.[$s][$t] | type == "string") then .[$s][$t]
      else error("invalid pin value") end
    else error("invalid set entry") end
  ' <<<"$pin_json"
}

# Checks whether no other [set][type] entry in the pin file maps to <udid>. Optional 4th arg:
# pre-read pin JSON. Returns 0 if unique (or no pin file), 3 if duplicate, 1 on operational error.
_sim_set_pin_is_unique() {
  local set=$1 type=$2 udid=$3 pin_json=${4:-}
  if (( $# < 4 )); then
    pin_json=$(_sim_set_pin_read) || return 1
  fi
  [[ -n $pin_json ]] || return 0
  local rc=0
  jq -e --arg s "$set" --arg t "$type" --arg u "$udid" '
    [to_entries[]
     | select(.key != "sets" and (.value | type == "object"))
     | .key as $k
     | .value | to_entries[]
     | select(.value == $u and ($k != $s or .key != $t))] | length == 0
  ' <<<"$pin_json" >/dev/null || rc=$?
  if (( rc == 0 )); then
    return 0
  elif (( rc == 1 )); then
    return 3
  fi
  print -u2 "sim-set: failed to check pin uniqueness for $set/$type -> $udid"
  return 1
}

# Pins [set][type] -> <udid>. Returns 0 on success, 3 if <udid> is already pinned under another
# set or type, and 1 on any other failure (lock timeout, jq/write error).
_sim_set_pin_put() {
  local set=$1 type=$2 udid=$3
  local jq_conflict='
    [to_entries[]
     | select(.key != "sets" and (.value | type == "object"))
     | .key as $k
     | .value | to_entries[]
     | select(.value == $u and ($k != $s or .key != $t))] | length > 0
  '
  local jq_put='
    (if (.sets | type == "number" and . >= 1 and . <= 8 and floor == .) then . else .sets = 2 end)
    | .[$s] = ((if (.[$s] | type) == "object" then .[$s] else {} end) + {($t): $u})
  '
  local rc=0
  /usr/bin/lockf -k -t 120 "$SIM_SET_PIN_LOCK" zsh -c '
    set -euo pipefail
    zmodload zsh/datetime 2>/dev/null || true
    pin=$1 setn=$2 type=$3 udid=$4 jq_conflict=$5 jq_put=$6 schema=$7
    mkdir -p "${pin:h}"
    cur="{}"
    if [[ -e $pin || -L $pin ]]; then
      if ! raw=$(cat -- "$pin"); then
        print -u2 "sim-set: failed to read pin file ($pin)"
        exit 1
      fi
      corrupt=0
      if [[ -z ${raw//[[:space:]]/} ]]; then
        corrupt=1
      else
        val_rc=0
        parsed=$(jq -s -e -c "if length == 1 and (.[0] | ($schema)) then .[0] else false end" <<<"$raw" 2>&1) || val_rc=$?
        if (( val_rc == 0 )) && [[ $parsed == \{*\} ]]; then
          cur=$parsed
        elif (( val_rc == 1 )) && [[ $parsed == false ]]; then
          corrupt=1
        elif (( val_rc == 4 || val_rc == 5 )) && [[ $parsed == *"parse error:"* ]]; then
          corrupt=1
        else
          print -u2 "sim-set: failed to validate pin file ($pin): $parsed"
          exit 1
        fi
      fi
      if (( corrupt )); then
        bad="${pin}.bad-${EPOCHSECONDS:-$(date +%s)}"
        if ! mv -f "$pin" "$bad"; then
          print -u2 "sim-set: could not move invalid pin file aside ($pin -> $bad)"
          exit 1
        fi
        print -u2 "sim-set: invalid pin file moved aside to $bad"
        cur="{}"
      fi
    fi
    conflict_rc=0
    jq -e --arg s "$setn" --arg t "$type" --arg u "$udid" "$jq_conflict" <<<"$cur" >/dev/null || conflict_rc=$?
    if (( conflict_rc == 0 )); then
      exit 3
    elif (( conflict_rc != 1 )); then
      exit 1
    fi
    tmp=$(mktemp "${pin:h}/.plain-sim-set.XXXXXX")
    trap "rm -f -- ${(q)tmp}" EXIT
    if ! jq -e --arg s "$setn" --arg t "$type" --arg u "$udid" "$jq_put" <<<"$cur" >"$tmp"; then
      rm -f -- "$tmp"
      exit 1
    fi
    if [[ ! -s $tmp ]] || ! jq -s -e "length == 1 and (.[0] | ($schema))" "$tmp" >/dev/null 2>&1; then
      rm -f -- "$tmp"
      exit 1
    fi
    mv -f "$tmp" "$pin"
    trap - EXIT
  ' sim-pin-put "$SIM_SET_PIN" "$set" "$type" "$udid" "$jq_conflict" "$jq_put" "$SIM_SET_PIN_SCHEMA" || rc=$?
  if (( rc == 0 || rc == 3 )); then
    return $rc
  fi
  return 1
}

sim_set_set_count() {
  local n=$1
  if [[ ! $n =~ '^[1-9][0-9]*$' ]] || (( n > SIM_SET_MAX )); then
    print -u2 "sim-set: sets must be an integer 1..$SIM_SET_MAX: $n"
    return 1
  fi
  /usr/bin/lockf -k -t 120 "$SIM_SET_PIN_LOCK" zsh -c '
    set -euo pipefail
    zmodload zsh/datetime 2>/dev/null || true
    pin=$1 n=$2 schema=$3
    mkdir -p "${pin:h}"
    cur="{}"
    if [[ -e $pin || -L $pin ]]; then
      if ! raw=$(cat -- "$pin"); then
        print -u2 "sim-set: failed to read pin file ($pin)"
        exit 1
      fi
      corrupt=0
      if [[ -z ${raw//[[:space:]]/} ]]; then
        corrupt=1
      else
        val_rc=0
        parsed=$(jq -s -e -c "if length == 1 and (.[0] | ($schema)) then .[0] else false end" <<<"$raw" 2>&1) || val_rc=$?
        if (( val_rc == 0 )) && [[ $parsed == \{*\} ]]; then
          cur=$parsed
        elif (( val_rc == 1 )) && [[ $parsed == false ]]; then
          corrupt=1
        elif (( val_rc == 4 || val_rc == 5 )) && [[ $parsed == *"parse error:"* ]]; then
          corrupt=1
        else
          print -u2 "sim-set: failed to validate pin file ($pin): $parsed"
          exit 1
        fi
      fi
      if (( corrupt )); then
        bad="${pin}.bad-${EPOCHSECONDS:-$(date +%s)}"
        if ! mv -f "$pin" "$bad"; then
          print -u2 "sim-set: could not move invalid pin file aside ($pin -> $bad)"
          exit 1
        fi
        print -u2 "sim-set: invalid pin file moved aside to $bad"
        cur="{}"
      fi
    fi
    tmp=$(mktemp "${pin:h}/.plain-sim-set.XXXXXX")
    trap "rm -f -- ${(q)tmp}" EXIT
    if ! jq --argjson n "$n" ".sets = \$n" <<<"$cur" >"$tmp"; then
      rm -f -- "$tmp"
      exit 1
    fi
    if [[ ! -s $tmp ]] || ! jq -s -e "length == 1 and (.[0] | ($schema))" "$tmp" >/dev/null 2>&1; then
      rm -f -- "$tmp"
      exit 1
    fi
    mv -f "$tmp" "$pin"
    trap - EXIT
  ' sim-pin-sets "$SIM_SET_PIN" "$n" "$SIM_SET_PIN_SCHEMA"
}

_sim_device_runtime() {
  local json
  json=$(with_timeout 30 xcrun simctl list devices -j) || return 1
  jq -r --arg u "$1" \
    '[.devices | to_entries[] | select(any(.value[]; .udid == $u)) | .key][0] // empty' <<<"$json"
}

_sim_device_name() {
  local json
  json=$(with_timeout 30 xcrun simctl list devices -j) || return 1
  jq -r --arg u "$1" \
    '[.devices[][] | select(.udid == $u) | .name][0] // empty' <<<"$json"
}

_sim_device_state() {
  local json
  json=$(with_timeout 30 xcrun simctl list devices -j 2>/dev/null) || return 1
  jq -r --arg u "$1" \
    '[.devices[][] | select(.udid == $u) | .state][0] // empty' <<<"$json" 2>/dev/null || return 1
}

# Shuts down <udid> and waits up to 120 s until simctl reports state "Shutdown".
_sim_set_shutdown() {
  local udid=$1 state="" name="" elapsed=0 start=$EPOCHSECONDS last_cmd=$EPOCHSECONDS
  _SIM_SET_SHUTDOWN_FAILED=0
  [[ -n $udid ]] || { _SIM_SET_SHUTDOWN_FAILED=1; return 1; }
  with_timeout 30 xcrun simctl shutdown "$udid" 2>/dev/null || true
  while true; do
    state=$(_sim_device_state "$udid") || state=""
    [[ $state == Shutdown ]] && return 0
    elapsed=$(( EPOCHSECONDS - start ))
    if (( elapsed >= 120 )); then
      [[ -n $state ]] && name=$(_sim_device_name "$udid" 2>/dev/null || true)
      print -u2 "sim-set: ${name:-$udid} ($udid) did not shut down within 120 s (state: ${state:-unknown})"
      _SIM_SET_SHUTDOWN_FAILED=1
      return 1
    fi
    if (( EPOCHSECONDS - last_cmd >= 15 )); then
      with_timeout 30 xcrun simctl shutdown "$udid" 2>/dev/null || true
      last_cmd=$EPOCHSECONDS
    fi
    sleep 1
  done
}

# Shuts down any simulator pinned to <set> that was left non-Shutdown by an earlier job.
_sim_set_reconcile() {
  local set=$1
  local pin_json
  pin_json=$(_sim_set_pin_read) || return 1
  [[ -n $pin_json ]] || return 0

  local pins_out
  pins_out=$(jq -r --arg s "$set" '
    if (.[$s] == null) then empty
    elif (.[$s] | type == "object") then
      .[$s] | to_entries[]
      | if (.value | type == "string") then [.key, .value] | join("\u001f")
        else error("invalid pin entry") end
    else error("invalid set entry") end
  ' <<<"$pin_json") || {
    print -u2 "sim-set: invalid pin data for set $set ($SIM_SET_PIN)"
    return 1
  }
  [[ -n $pins_out ]] || return 0
  local -a pins=(${(f)pins_out})

  local devices_json devicetypes_json pin type u info state name devtype avail base expected_name uniq_rc
  devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
    print -u2 "sim-set: failed to list simulators during reconcile (set $set)"
    return 1
  }
  jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
    print -u2 "sim-set: invalid simulator list during reconcile (set $set)"
    return 1
  }
  devicetypes_json=$(with_timeout 30 xcrun simctl list devicetypes -j) || {
    print -u2 "sim-set: failed to list device types during reconcile (set $set)"
    return 1
  }
  jq -e '.devicetypes | type == "array"' <<<"$devicetypes_json" >/dev/null || {
    print -u2 "sim-set: invalid device types list during reconcile (set $set)"
    return 1
  }

  for pin in $pins; do
    [[ -n $pin ]] || continue
    IFS=$'\x1f' read -r type u <<<"$pin"
    [[ -n $type && -n $u ]] || continue
    info=$(jq -r --arg u "$u" '
      [.devices[][] | select(.udid == $u)
       | [(.state // ""), (.name // ""), (.deviceTypeIdentifier // ""), (.isAvailable | tostring)]
       | join("\u001f")][0] // empty
    ' <<<"$devices_json") || {
      print -u2 "sim-set: failed to read simulator info during reconcile (set $set)"
      return 1
    }
    [[ -n $info ]] || continue
    IFS=$'\x1f' read -r state name devtype avail <<<"$info"
    base=$(jq -r --arg id "$type" \
      '[.devicetypes[] | select(.identifier == $id) | .name][0] // empty' \
      <<<"$devicetypes_json") || {
      print -u2 "sim-set: failed to resolve device type during reconcile ($type)"
      return 1
    }
    if [[ -n $base ]]; then
      if (( set == 1 )); then expected_name=$base; else expected_name="$base ($set)"; fi
    else
      expected_name=""
    fi
    uniq_rc=0
    _sim_set_pin_is_unique "$set" "$type" "$u" "$pin_json" || uniq_rc=$?
    if (( uniq_rc != 0 && uniq_rc != 3 )); then
      return 1
    fi
    if [[ -z $expected_name || $name != "$expected_name" || $devtype != "$type" || $avail != true ]] \
       || (( uniq_rc == 3 )); then
      print -u2 "sim-set: pin $set/$type -> $u does not match; ignored"
      continue
    fi
    if [[ $state != Shutdown ]]; then
      _sim_set_shutdown "$u" || return 1
      print -u2 "sim-set: ${name:-$u} (set $set) was left booted by an earlier job; shut down"
    fi
  done
  return 0
}

# Prints the newest installed iOS runtime that runs <device type id>, so an Xcode update needs no edit here.
# Some versions come as two runtimes, one of them for a single model.
sim_runtime_for() {
  local type=$1 json rt
  json=$(with_timeout 30 xcrun simctl list runtimes -j) || { print -u2 "sim_runtime_for: failed to list runtimes"; return 2; }
  rt=$(jq -r --arg t "$type" '[.runtimes[]
    | select(.isAvailable == true and (.identifier | contains(".SimRuntime.iOS-")))
    | select(any(.supportedDeviceTypes[]?; .identifier == $t))]
    | sort_by(.version | split(".") | map(tonumber)) | last | .identifier // empty' <<<"$json") || return 2
  [[ -n $rt ]] || { print -u2 "sim_runtime_for: no installed iOS runtime runs ${type##*.}"; return 1; }
  print -r -- "$rt"
}

# Prints "<runtime> <buildversion>" (returns 0), returns 1 if not installed, 2 on operational error.
_sim_runtime_stamp() {
  local rt=$1 json=${2:-} bv
  if (( $# < 2 )); then
    json=$(with_timeout 30 xcrun simctl list runtimes -j) || return 2
  fi
  bv=$(jq -r --arg id "$rt" \
    '[.runtimes[] | select(.identifier == $id) | .buildversion][0] // empty' <<<"$json") || return 2
  [[ -n $bv ]] || return 1
  print -r -- "$rt $bv"
}

# Returns 0 when <udid>'s saved clean copy exists and matches <runtime>'s build stamp,
# 1 when missing or stale, 3 when <runtime> is not installed, and 2 on operational error.
_sim_set_clean_ok() {
  local udid=$1 runtime=$2
  local devdir=$SIM_SET_DEVICES/$udid
  local stamp ready="" rc=0
  if (( $# >= 3 )); then
    stamp=$(_sim_runtime_stamp "$runtime" "$3") || rc=$?
  else
    stamp=$(_sim_runtime_stamp "$runtime") || rc=$?
  fi
  if (( rc == 2 )); then
    return 2
  elif (( rc != 0 )); then
    return 3
  fi
  [[ -d $devdir/plain-clean && -f $devdir/plain-clean-ready ]] || return 1
  ready=$(cat -- "$devdir/plain-clean-ready") || return 2
  [[ $ready == "$stamp" ]]
}

_sim_set_of_udid() {
  local pin_json
  pin_json=$(_sim_set_pin_read) || return 1
  [[ -n $pin_json ]] || return 0
  jq -r --arg u "$1" '
    [to_entries[] | select(.key != "sets" and (.value | type == "object"))
     | .key as $k | .value | to_entries[] | select(.value == $u) | $k][0] // empty
  ' <<<"$pin_json"
}

# --- Simulator sets ---

# Plain name for <set> <device type id>: "iPhone 17" for set 1, "iPhone 17 (n)" for set n > 1.
sim_set_name() {
  local set=$1 type=$2 json base
  if [[ ! $set =~ '^[1-9][0-9]*$' ]] || (( set > SIM_SET_MAX )); then
    print -u2 "sim_set_name: set must be an integer 1..$SIM_SET_MAX: $set"
    return 1
  fi
  json=$(with_timeout 30 xcrun simctl list devicetypes -j) || {
    print -u2 "sim_set_name: failed to list device types"
    return 1
  }
  base=$(jq -r --arg id "$type" \
    '[.devicetypes[] | select(.identifier == $id) | .name][0] // empty' <<<"$json") || {
    print -u2 "sim_set_name: failed to parse device types"
    return 1
  }
  [[ -n $base ]] || { print -u2 "sim_set_name: unknown device type: $type"; return 1; }
  if (( set == 1 )); then
    print -r -- "$base"
  else
    print -r -- "$base ($set)"
  fi
}

# Tries each other configured or pinned set once without waiting; if free, reconciles it and releases at once.
_sim_set_reconcile_idle() {
  local sets=$1 other f mfd fd rc pin_json pinned_sets p
  local -a targets=()
  local -A seen=()
  for (( other = 1; other <= sets && other <= SIM_SET_MAX; other++ )); do
    targets+=($other)
    seen[$other]=1
  done
  if pin_json=$(_sim_set_pin_read); then
    if [[ -n $pin_json ]]; then
      pinned_sets=$(jq -r '
        [keys[] | select(. != "sets" and test("\\A[1-8]\\z")) | tonumber] | sort[]
      ' <<<"$pin_json") || {
        print -u2 "sim-set: idle reconcile: failed to read pinned sets from $SIM_SET_PIN"
        pinned_sets=""
      }
      for p in ${(f)pinned_sets}; do
        [[ $p =~ '^[1-9][0-9]*$' ]] && (( p <= SIM_SET_MAX )) || continue
        (( ${+seen[$p]} )) && continue
        targets+=($p)
        seen[$p]=1
      done
    fi
  else
    print -u2 "sim-set: idle reconcile: could not read pin file; trying configured sets only"
  fi
  for other in $targets; do
    [[ $other == ${SIM_SET:-} || -n ${SIM_SET_EXTRA_FDS[$other]:-} ]] && continue
    if ! { : >>"$SIM_SET_MAINT_LOCK"; } 2>/dev/null; then
      print -u2 "sim-set: idle reconcile: cannot create $SIM_SET_MAINT_LOCK"
      continue
    fi
    mfd=""
    rc=0
    zsystem flock -r -t 1 -f mfd "$SIM_SET_MAINT_LOCK" 2>/dev/null || rc=$?
    if (( rc == 2 )); then
      continue
    elif (( rc != 0 )); then
      print -u2 "sim-set: idle reconcile: failed to lock $SIM_SET_MAINT_LOCK (status $rc)"
      continue
    fi
    f="/tmp/plain-simset-$other.lock"
    if ! { : >>"$f"; } 2>/dev/null; then
      zsystem flock -u "$mfd" 2>/dev/null || true
      print -u2 "sim-set: idle reconcile: cannot create $f"
      continue
    fi
    fd=""
    rc=0
    zsystem flock -t 1 -f fd "$f" 2>/dev/null || rc=$?
    zsystem flock -u "$mfd" 2>/dev/null || true
    if (( rc == 2 )); then
      continue
    elif (( rc != 0 )); then
      print -u2 "sim-set: idle reconcile: failed to lock $f (status $rc)"
      continue
    fi
    if ! _sim_set_reconcile "$other"; then
      print -u2 "sim-set: idle reconcile failed for set $other"
    fi
    zsystem flock -u "$fd" 2>/dev/null || true
  done
  return 0
}

# Claims one free simulator set for the life of this shell (sets SIM_SET and SIM_SET_FD).
# Must be called directly (not in a subshell). Calling it twice in one shell is a no-op.
sim_set_claim() {
  [[ -n ${SIM_SET:-} ]] && return 0
  local sets n waited=0
  local -a candidates=()
  if [[ -n ${PLAIN_SIM_SETS:-} ]]; then
    if [[ ! $PLAIN_SIM_SETS =~ '^[1-9][0-9]*$' ]] || (( PLAIN_SIM_SETS > SIM_SET_MAX )); then
      print -u2 "sim_set_claim: PLAIN_SIM_SETS must be an integer 1..$SIM_SET_MAX: $PLAIN_SIM_SETS"
      return 1
    fi
    sets=$PLAIN_SIM_SETS
  else
    sets=$(_sim_set_pin_sets) || return 1
  fi
  if [[ -n ${PLAIN_SIM_SET:-} ]]; then
    if [[ ! $PLAIN_SIM_SET =~ '^[1-9][0-9]*$' ]] || (( PLAIN_SIM_SET > SIM_SET_MAX )); then
      print -u2 "sim_set_claim: PLAIN_SIM_SET must be an integer 1..$SIM_SET_MAX: $PLAIN_SIM_SET"
      return 1
    fi
    candidates=($PLAIN_SIM_SET)
  else
    for (( n = 1; n <= sets; n++ )); do candidates+=($n); done
  fi

  local deadline=$(( EPOCHSECONDS + 21600 )) f mfd rc
  while true; do
    for n in $candidates; do
      [[ -n ${SIM_SET_EXTRA_FDS[$n]:-} ]] && continue
      { : >>"$SIM_SET_MAINT_LOCK"; } 2>/dev/null || {
        print -u2 "sim-set: cannot create $SIM_SET_MAINT_LOCK"
        return 1
      }
      mfd=""
      rc=0
      zsystem flock -r -t 1 -f mfd "$SIM_SET_MAINT_LOCK" 2>/dev/null || rc=$?
      if (( rc == 2 )); then
        break
      elif (( rc != 0 )); then
        print -u2 "sim-set: failed to lock $SIM_SET_MAINT_LOCK (status $rc)"
        return 1
      fi
      f="/tmp/plain-simset-$n.lock"
      if ! { : >>"$f"; } 2>/dev/null; then
        zsystem flock -u "$mfd" 2>/dev/null || true
        print -u2 "sim-set: cannot create $f"
        return 1
      fi
      rc=0
      zsystem flock -t 1 -f SIM_SET_FD "$f" 2>/dev/null || rc=$?
      if (( rc == 0 )); then
        zsystem flock -u "$mfd" 2>/dev/null || true
        SIM_SET=$n
        if ! _sim_set_reconcile "$n"; then
          zsystem flock -u "$SIM_SET_FD" 2>/dev/null || true
          SIM_SET=""
          SIM_SET_FD=""
          return 1
        fi
        _sim_set_reconcile_idle "$sets"
        return 0
      fi
      zsystem flock -u "$mfd" 2>/dev/null || true
      if (( rc != 2 )); then
        print -u2 "sim-set: failed to lock $f (status $rc)"
        return 1
      fi
    done
    if (( EPOCHSECONDS >= deadline )); then
      print -u2 "sim_set_claim: no free simulator set after 6 hours"
      return 1
    fi
    if (( ! waited )); then
      print -u2 "waiting for a free simulator set"
      waited=1
    fi
    sleep 5
  done
}

# Claims an additional simulator set <n> in a second fd for jobs that need two devices at once.
sim_set_claim_extra() {
  local n=$1
  if [[ ! $n =~ '^[1-9][0-9]*$' ]] || (( n > SIM_SET_MAX )); then
    print -u2 "sim_set_claim_extra: set must be an integer 1..$SIM_SET_MAX: $n"
    return 1
  fi
  [[ ${SIM_SET:-} == $n || -n ${SIM_SET_EXTRA_FDS[$n]:-} ]] && return 0

  local deadline=$(( EPOCHSECONDS + 21600 )) waited=0 fd mfd rc f="/tmp/plain-simset-$n.lock"
  while true; do
    { : >>"$SIM_SET_MAINT_LOCK"; } 2>/dev/null || {
      print -u2 "sim-set: cannot create $SIM_SET_MAINT_LOCK"
      return 1
    }
    mfd=""
    rc=0
    zsystem flock -r -t 1 -f mfd "$SIM_SET_MAINT_LOCK" 2>/dev/null || rc=$?
    if (( rc == 0 )); then
      if ! { : >>"$f"; } 2>/dev/null; then
        zsystem flock -u "$mfd" 2>/dev/null || true
        print -u2 "sim-set: cannot create $f"
        return 1
      fi
      fd=""
      rc=0
      zsystem flock -t 1 -f fd "$f" 2>/dev/null || rc=$?
      if (( rc == 0 )); then
        zsystem flock -u "$mfd" 2>/dev/null || true
        SIM_SET_EXTRA_FDS[$n]=$fd
        if ! _sim_set_reconcile "$n"; then
          zsystem flock -u "$fd" 2>/dev/null || true
          unset "SIM_SET_EXTRA_FDS[$n]"
          return 1
        fi
        return 0
      fi
      zsystem flock -u "$mfd" 2>/dev/null || true
      if (( rc != 2 )); then
        print -u2 "sim-set: failed to lock $f (status $rc)"
        return 1
      fi
    elif (( rc != 2 )); then
      print -u2 "sim-set: failed to lock $SIM_SET_MAINT_LOCK (status $rc)"
      return 1
    fi
    if (( EPOCHSECONDS >= deadline )); then
      print -u2 "sim_set_claim_extra: simulator set $n not free after 6 hours"
      return 1
    fi
    if (( ! waited )); then
      print -u2 "waiting for a free simulator set"
      waited=1
    fi
    sleep 5
  done
}

# Prints the udid of set <n>'s device for <device type id> <runtime id>. Set <n> must be claimed.
sim_set_device_in() {
  local set=$1 type=$2 runtime=$3
  if [[ ! $set =~ '^[1-9][0-9]*$' ]] || (( set > SIM_SET_MAX )); then
    print -u2 "sim_set_device_in: set must be an integer 1..$SIM_SET_MAX: $set"
    return 1
  fi
  if [[ ${SIM_SET:-} != $set && -z ${SIM_SET_EXTRA_FDS[$set]:-} ]]; then
    print -u2 "sim_set_device_in: set $set is not claimed (call sim_set_claim first)"
    return 1
  fi

  local name devices_json pinned pinned_info p_rt p_avail p_type p_name uniq_rc matches_out found udid
  name=$(sim_set_name "$set" "$type") || return 1
  [[ $name != plain-* ]] || { print -u2 "sim_set_device_in: refusing plain-* name: $name"; return 1; }
  devices_json=$(with_timeout 30 xcrun simctl list devices -j) || {
    print -u2 "sim_set_device_in: failed to list simulators"
    return 1
  }
  jq -e '.devices | type == "object"' <<<"$devices_json" >/dev/null || {
    print -u2 "sim_set_device_in: invalid simulator list"
    return 1
  }

  # (i) Pinned UDID for [set][type], if exact name, type, runtime, available and unique in the pin file.
  pinned=$(_sim_set_pin_get "$set" "$type") || return 1
  if [[ -n $pinned ]]; then
    pinned_info=$(jq -r --arg u "$pinned" '
      [.devices | to_entries[] | .key as $rt | .value[] | select(.udid == $u)
       | [$rt, (.isAvailable | tostring), (.deviceTypeIdentifier // ""), (.name // "")] | join("\u001f")][0] // empty
    ' <<<"$devices_json") || return 1
    if [[ -n $pinned_info ]]; then
      IFS=$'\x1f' read -r p_rt p_avail p_type p_name <<<"$pinned_info"
      uniq_rc=0
      _sim_set_pin_is_unique "$set" "$type" "$pinned" || uniq_rc=$?
      if (( uniq_rc != 0 && uniq_rc != 3 )); then
        return 1
      fi
      if [[ $p_avail == true && $p_rt == "$runtime" && $p_type == "$type" && $p_name == "$name" ]] \
         && (( uniq_rc == 0 )); then
        print -r -- "$pinned"
        return 0
      fi
    fi
  fi

  # (ii) Available device with exact name, type and runtime (adopts Xcode's stock devices as set 1).
  local -a matches=()
  matches_out=$(jq -r --arg n "$name" --arg t "$type" --arg rt "$runtime" '
    (.devices[$rt] // [])[]
    | select(.name == $n and (.name | startswith("plain-") | not)
             and .deviceTypeIdentifier == $t and .isAvailable == true)
    | .udid
  ' <<<"$devices_json") || return 1
  if [[ -n $matches_out ]]; then
    matches=(${(f)matches_out})
  fi
  local put_rc
  for found in $matches; do
    [[ -n $found ]] || continue
    put_rc=0
    _sim_set_pin_put "$set" "$type" "$found" || put_rc=$?
    if (( put_rc == 0 )); then
      print -r -- "$found"
      return 0
    elif (( put_rc != 3 )); then
      return 1
    fi
  done

  # (iii) Create and pin. Unavailable same-named devices are left alone (jobs never delete).
  udid=$(with_timeout 60 xcrun simctl create "$name" "$type" "$runtime") || return 1
  _sim_set_pin_put "$set" "$type" "$udid" || return 1
  print -r -- "$udid"
}

# Prints the udid of the claimed set's device for <device type id> <runtime id>.
sim_set_device() {
  [[ -n ${SIM_SET:-} ]] || { print -u2 "sim_set_device: call sim_set_claim first"; return 1; }
  sim_set_device_in "$SIM_SET" "$1" "$2"
}

# Invalidates <devdir>'s saved clean copy: ready marker first, then plain-clean/ only once gone.
_sim_set_drop_clean() {
  local devdir=$1
  rm -f "$devdir/plain-clean-ready" || return 1
  [[ ! -e $devdir/plain-clean-ready && ! -L $devdir/plain-clean-ready ]] || return 1
  rm -rf "$devdir/plain-clean"
}

# Removes stale prime and restore staging entries from <devdir> (must be shut down first).
_sim_set_clean_stages() {
  local devdir=$1
  local -a stale=(
    "$devdir"/plain-clean.new.*(N)
    "$devdir"/plain-clean-ready.new.*(N)
    "$devdir"/data.restore.*(N)
    "$devdir"/data.old.*(N)
  )
  (( ${#stale} )) || return 0
  rm -rf -- $stale
}

# Makes <udid>'s saved clean copy (plain-clean/) after first-boot setup and quiet-daemon pruning.
sim_set_prime() {
  local udid=$1
  [[ -n $udid && $udid =~ '^[0-9A-Fa-f-]+$' && -d $SIM_SET_DEVICES/$udid ]] || {
    print -u2 "sim_set_prime: invalid simulator udid: $udid"
    return 1
  }
  local devdir=$SIM_SET_DEVICES/$udid
  local runtime stamp
  runtime=$(_sim_device_runtime "$udid") || { print -u2 "sim_set_prime: failed to list simulators"; return 1; }
  [[ -n $runtime ]] || { print -u2 "sim_set_prime: simulator $udid not found"; return 1; }
  stamp=$(_sim_runtime_stamp "$runtime") || { print -u2 "sim_set_prime: runtime $runtime not found"; return 1; }

  _sim_set_shutdown "$udid" || return 1
  _sim_set_drop_clean "$devdir" || return 1
  with_timeout 120 xcrun simctl erase "$udid" || return 1
  if ! with_timeout 60 xcrun simctl boot "$udid" || ! with_timeout 900 xcrun simctl bootstatus "$udid" -b >/dev/null; then
    _sim_set_shutdown "$udid" || true
    return 1
  fi
  # The first boot keeps setting up for a while after bootstatus returns.
  sleep 60

  # Background daemons no job needs (SIM_QUIET_LABELS): off in the clean copy and every restore.
  local l id posters disabled_list
  for l in $SIM_QUIET_LABELS; do
    with_timeout 60 xcrun simctl spawn "$udid" launchctl disable "system/$l" >/dev/null 2>&1 || true
  done
  # The wallpaper ("poster") extensions: in the 27.2 runtime PosterBoard keeps relaunching them
  # (MercuryPoster, GradientPoster, CollectionsPoster, AegirPoster...), about 3 cores in all on
  # a booted simulator. pluginkit -e ignore turns them off; the choice survives reboots and
  # restores. PosterBoard itself, SpringBoard and the Home Screen stay.
  posters=$(with_timeout 60 xcrun simctl spawn "$udid" pluginkit -m -A 2>/dev/null | { grep -i poster || true; } | sed -E 's/^[^A-Za-z]*//; s/\(.*//') || posters=""
  for id in ${(f)posters}; do
    [[ -n $id ]] || continue
    with_timeout 60 xcrun simctl spawn "$udid" pluginkit -e ignore -i "$id" >/dev/null 2>&1 || true
  done
  # What took, kept beside the clean copy for a reader (a label a later runtime renamed is skipped).
  disabled_list=$(with_timeout 60 xcrun simctl spawn "$udid" launchctl print-disabled system 2>/dev/null | grep -F "=> disabled" || true)

  _sim_set_shutdown "$udid" || return 1
  if [[ -n $disabled_list ]]; then
    print -r -- "$disabled_list" >"$devdir/plain-clean-disabled.txt"
  else
    : >"$devdir/plain-clean-disabled.txt"
  fi
  # Xcode 27.2 release notes: cloning a 27.2 device can fail on the permissions of these files; the
  # documented workaround removes them from the source device.
  find "$devdir/data" -name "*.sb-????????-??????" -delete 2>/dev/null || true

  # Stage and publish directly in the claiming shell (never a subshell or pipeline).
  local stage="$devdir/plain-clean.new.$$"
  local ready_stage="$devdir/plain-clean-ready.new.$$"
  _sim_set_clean_stages "$devdir" || return 1
  if ! cp -cR "$devdir/data" "$stage" \
     || ! _sim_set_drop_clean "$devdir" \
     || ! mv "$stage" "$devdir/plain-clean"; then
    rm -rf "$stage" 2>/dev/null || true
    _sim_set_drop_clean "$devdir" 2>/dev/null || true
    return 1
  fi
  if ! print -r -- "$stamp" >"$ready_stage" \
     || ! mv -f "$ready_stage" "$devdir/plain-clean-ready"; then
    rm -f "$ready_stage" "$devdir/plain-clean-ready" 2>/dev/null || true
    return 1
  fi
}

# Puts <udid>'s clean copy in place of its data/ (<name> for messages). The device must be shut down,
# its stages cleaned and its clean copy good. Returns 0 when done, 1 when the copy failed (data/ is as
# it was, or missing), 2 when the old data could not be removed or nothing could be tried.
# Publishes directly in the claiming shell (never a subshell or pipeline): clone plain-clean/ to
# stage, move live data/ aside, move stage into place, then remove the old copy. Every restore
# publishes a fresh full copy of plain-clean/, so a device whose data/ is partial or missing after a
# kill is fully repaired by the next reset.
_sim_set_restore() {
  local devdir=$SIM_SET_DEVICES/$1 name=$2
  local stage="$devdir/data.restore.$$" old="$devdir/data.old.$$" errfile="" err="" restore_ok=1
  errfile=$(mktemp "${TMPDIR:-/tmp}/plain-simset-err.XXXXXX") || {
    print -u2 "sim-set: $name: could not create temp file for restore"
    return 2
  }
  if ! cp -cR "$devdir/plain-clean" "$stage" 2>"$errfile"; then
    restore_ok=0
  elif [[ -e $devdir/data || -L $devdir/data ]] && ! mv "$devdir/data" "$old" 2>>"$errfile"; then
    restore_ok=0
  elif ! mv "$stage" "$devdir/data" 2>>"$errfile"; then
    restore_ok=0
  fi
  if [[ -f $errfile ]]; then
    err=$(<"$errfile") || err=""
  fi
  rm -f "$errfile" 2>/dev/null || true
  if (( ! restore_ok )); then
    rm -rf "$stage" 2>/dev/null || true
    if [[ ! -e $devdir/data && ! -L $devdir/data && ( -e $old || -L $old ) ]]; then
      mv "$old" "$devdir/data" 2>/dev/null || rm -rf "$old" 2>/dev/null || true
    else
      rm -rf "$old" 2>/dev/null || true
    fi
    print -u2 "sim-set: $name: restore copy failed (${err:-error})"
    return 1
  fi
  if [[ -e $old || -L $old ]] && ! rm -rf "$old"; then
    print -u2 "sim-set: $name: failed to remove old data dir ($old)"
    return 2
  fi
  return 0
}

# The mark of a device put back at the end of a job and not touched since. It lives inside data/, so
# whatever replaces or erases data/ (an older copy of this file too) takes it away, and it holds the
# runtime build and when simctl says the device was last used, so a boot by anyone else makes it void.
_sim_set_clean_mark() { print -r -- "$SIM_SET_DEVICES/$1/data/.plain-clean-now"; }

# Prints "<state>|<last used>" of <udid>; fails when simctl does not say both.
_sim_device_used() {
  local json
  json=$(with_timeout 30 xcrun simctl list devices -j 2>/dev/null) || return 1
  jq -e -r --arg u "$1" \
    '[.devices[][] | select(.udid == $u) | select(.state and .lastUsedAt) | "\(.state)|\(.lastUsedAt)"][0] // empty' <<<"$json" 2>/dev/null
}

# Removes <udid>'s mark. Fails when it is still there.
_sim_set_unmark() {
  local mark=$(_sim_set_clean_mark "$1")
  rm -f -- "$mark" 2>/dev/null
  [[ ! -e $mark && ! -L $mark ]]
}

# Returns 0 only when <udid> (<runtime id>) is surely as its clean copy: marked, shut down, not booted
# since, the same runtime build. The mark is gone afterwards, whatever the answer; one that cannot be
# removed counts as none.
_sim_set_take_clean() {
  local udid=$1 runtime=$2 mark said="" used stamp
  mark=$(_sim_set_clean_mark "$udid")
  [[ -f $mark && ! -L $mark ]] || { _sim_set_unmark "$udid"; return 1; }
  said=$(<"$mark") || said=""
  _sim_set_unmark "$udid" || return 1
  _sim_set_clean_ok "$udid" "$runtime" || return 1
  stamp=$(<"$SIM_SET_DEVICES/$udid/plain-clean-ready") || return 1
  # Asked last: what else takes time is done, so nothing boots the device unseen meanwhile.
  used=$(_sim_device_used "$udid") || return 1
  [[ $used == Shutdown\|?* && $said == "$stamp|${used#*|}" ]]
}

# Puts <udid> back to its clean copy at the end of a job and marks it. A device without a good clean
# copy, or not surely shut down, stays as it is, unmarked. Without a "last used" there is no mark.
_sim_set_put_back() {
  local udid=$1 runtime=${SIM_SET_RUNTIMES[$1]:-} start=$EPOCHSECONDS name used stamp mark
  local devdir=$SIM_SET_DEVICES/$udid
  [[ -n $runtime && $udid =~ '^[0-9A-Fa-f-]+$' && -d $devdir ]] || return 0
  _sim_set_clean_ok "$udid" "$runtime" 2>/dev/null || return 0
  name=$(_sim_device_name "$udid" 2>/dev/null) || name=""
  name=${name:-$udid}
  _sim_set_clean_stages "$devdir" || return 1
  if used=$(_sim_device_used "$udid"); then
    [[ $used == Shutdown\|?* ]] || return 1
  else
    used=""
    [[ $(_sim_device_state "$udid") == Shutdown ]] || return 1
  fi
  _sim_set_restore "$udid" "$name" || return 1
  if [[ -n $used ]]; then
    mark=$(_sim_set_clean_mark "$udid")
    { stamp=$(<"$devdir/plain-clean-ready") && print -r -- "$stamp|${used#*|}" >"$mark"; } || { _sim_set_unmark "$udid"; return 1; }
  fi
  print -u2 "sim-set: $name: put back in $(( EPOCHSECONDS - start )) s"
}

# Resets <udid> (<runtime id>) before a job boots it: restores its saved clean copy (priming once
# per runtime build), or erases when PLAIN_SIM_RESET=erase, when priming is needed with under
# 25 GB free, or on prime/restore error. A device the last job put back (its mark) is clean already.
sim_set_reset() {
  local udid=$1 runtime=$2
  [[ -n $udid && $udid =~ '^[0-9A-Fa-f-]+$' && -d $SIM_SET_DEVICES/$udid ]] || {
    print -u2 "sim_set_reset: invalid simulator udid: $udid"
    return 1
  }
  (( ${SIM_SET_USED[(Ie)$udid]} )) || SIM_SET_USED+=($udid)
  SIM_SET_RUNTIMES[$udid]=$runtime

  local mode=${PLAIN_SIM_RESET:-restore}
  [[ $mode == (restore|erase) ]] || {
    print -u2 "sim_set_reset: PLAIN_SIM_RESET must be restore or erase (got $mode)"
    return 1
  }

  local start=$EPOCHSECONDS
  local devdir=$SIM_SET_DEVICES/$udid
  local name set_num
  name=$(_sim_device_name "$udid") || {
    print -u2 "sim_set_reset: failed to list simulators"
    return 1
  }
  [[ -n $name ]] || name=$udid
  set_num=$(_sim_set_of_udid "$udid") || return 1
  [[ -n $set_num ]] || set_num=${SIM_SET:-?}

  # The mark goes here, before anything can boot the device: from now on it is in doubt.
  if _sim_set_take_clean "$udid" "$runtime" && [[ $mode == restore ]]; then
    print -u2 "sim-set: $name (set $set_num): clean since its last job, checked in $(( EPOCHSECONDS - start )) s"
    return 0
  fi

  _sim_set_shutdown "$udid" || return 1

  if ! _sim_set_clean_stages "$devdir"; then
    print -u2 "sim-set: $name: failed to remove stale stage dir"
    return 1
  fi

  local used_mode=$mode
  if [[ $used_mode == restore ]]; then
    local clean_rc=0
    _sim_set_clean_ok "$udid" "$runtime" || clean_rc=$?
    if (( clean_rc == 2 )); then
      print -u2 "sim_set_reset: failed to verify clean copy ($runtime)"
      return 1
    elif (( clean_rc == 3 )); then
      print -u2 "sim_set_reset: unknown runtime $runtime"
      return 1
    elif (( clean_rc != 0 )); then
      local free_kb
      free_kb=$(df -k "$SIM_SET_DEVICES" | awk 'NR == 2 { print $4 }')
      if (( ${free_kb:-0} < 25 * 1024 * 1024 )); then
        print -u2 "sim-set: $name: erase (under 25 GB free)"
        used_mode=erase
      else
        _SIM_SET_SHUTDOWN_FAILED=0
        if ! sim_set_prime "$udid"; then
          (( _SIM_SET_SHUTDOWN_FAILED )) && return 1
          _sim_set_shutdown "$udid" || return 1
          print -u2 "sim-set: $name: prime failed; erase for this job"
          _sim_set_drop_clean "$devdir" 2>/dev/null || true
          used_mode=erase
        fi
      fi
    fi
    if [[ $used_mode == restore ]]; then
      local restore_rc=0
      _sim_set_restore "$udid" "$name" || restore_rc=$?
      (( restore_rc == 2 )) && return 1
      if (( restore_rc != 0 )); then
        print -u2 "sim-set: $name: erasing and dropping clean copy"
        _sim_set_drop_clean "$devdir" 2>/dev/null || true
        used_mode=erase
      fi
    fi
  fi

  if [[ $used_mode == erase ]]; then
    with_timeout 120 xcrun simctl erase "$udid" || return 1
  fi

  print -u2 "sim-set: $name (set $set_num): reset by $used_mode in $(( EPOCHSECONDS - start )) s"
}

# Shuts down every device this shell reset in this job, then puts each back to its clean copy (for
# EXIT traps). Never deletes. All are shut down first: a job that is being killed gets that far.
# Reports what failed on stderr and returns 0 so EXIT traps keep the job's exit status; a device not
# put back has no mark, so the next job resets it.
sim_set_release_devices() {
  (( ${+SIM_SET_USED} )) || return 0
  local u
  local -a down=()
  for u in $SIM_SET_USED; do
    [[ -n $u ]] || continue
    if _sim_set_shutdown "$u"; then
      down+=($u)
    else
      print -u2 "sim-set: release failed to shut down $u"
    fi
  done
  for u in $down; do
    _sim_set_put_back "$u" || print -u2 "sim-set: $u was not put back; the next job resets it"
  done
  return 0
}
