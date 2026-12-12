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
# clean copy is primed once per runtime build; under 25 GB free, or on restore failure, reset
# falls back to erase. Jobs shut down every device they used on exit (sim_set_release_devices)
# and never delete set devices.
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
SIM_SET=${SIM_SET:-}
SIM_SET_FD=${SIM_SET_FD:-}
(( ${+SIM_SET_USED} )) || SIM_SET_USED=()
(( ${+SIM_SET_EXTRA_FDS} )) || typeset -gA SIM_SET_EXTRA_FDS

# The udid of the simulator with this exact name, or nothing.
sim_udid() {
  xcrun simctl list devices -j | jq -r --arg n "$1" '[.devices[][] | select(.name == $n)][0].udid // empty'
}

# Runs a command with a time limit (seconds). macOS has no `timeout`; the alarm survives exec.
with_timeout() {
  local secs=$1; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' $secs "$@"
}

# Boots <udid> and waits until it has finished booting (at most 10 minutes).
sim_boot() {
  xcrun simctl boot $1 2>/dev/null || true
  with_timeout 600 xcrun simctl bootstatus $1 >/dev/null
}

# --- Pin file helpers ---

_sim_set_pin_sets() {
  local n=1
  if [[ -f $SIM_SET_PIN ]]; then
    n=$(jq -r '.sets // 1' "$SIM_SET_PIN" 2>/dev/null || print 1)
  fi
  [[ $n =~ '^[1-9][0-9]*$' ]] || n=1
  print -r -- $n
}

_sim_set_pin_get() {
  [[ -f $SIM_SET_PIN ]] || return 0
  jq -r --arg s "$1" --arg t "$2" '.[$s][$t] // empty' "$SIM_SET_PIN" 2>/dev/null || true
}

_sim_set_pin_put() {
  local set=$1 type=$2 udid=$3
  /usr/bin/lockf -k -t 120 "$SIM_SET_PIN_LOCK" zsh -c '
    set -euo pipefail
    pin=$1 setn=$2 type=$3 udid=$4
    mkdir -p "${pin:h}"
    cur="{}"
    if [[ -f $pin ]]; then
      cur=$(jq -c "if type == \"object\" then . else {} end" "$pin" 2>/dev/null || print -r -- "{}")
    fi
    tmp=$(mktemp "${pin:h}/.plain-sim-set.XXXXXX")
    trap "rm -f -- ${(q)tmp}" EXIT
    jq --arg s "$setn" --arg t "$type" --arg u "$udid" \
      "(.sets //= 1) | .[\$s] = ((.[\$s] // {}) + {(\$t): \$u})" <<<"$cur" >"$tmp"
    mv -f "$tmp" "$pin"
    trap - EXIT
  ' sim-pin-put "$SIM_SET_PIN" "$set" "$type" "$udid"
}

sim_set_set_count() {
  local n=$1
  [[ $n =~ '^[1-9][0-9]*$' ]] || { print -u2 "sim-set: sets must be a positive integer: $n"; return 1; }
  /usr/bin/lockf -k -t 120 "$SIM_SET_PIN_LOCK" zsh -c '
    set -euo pipefail
    pin=$1 n=$2
    mkdir -p "${pin:h}"
    cur="{}"
    if [[ -f $pin ]]; then
      cur=$(jq -c "if type == \"object\" then . else {} end" "$pin" 2>/dev/null || print -r -- "{}")
    fi
    tmp=$(mktemp "${pin:h}/.plain-sim-set.XXXXXX")
    trap "rm -f -- ${(q)tmp}" EXIT
    jq --argjson n "$n" ".sets = \$n" <<<"$cur" >"$tmp"
    mv -f "$tmp" "$pin"
    trap - EXIT
  ' sim-pin-sets "$SIM_SET_PIN" "$n"
}

_sim_device_runtime() {
  xcrun simctl list devices -j | jq -r --arg u "$1" \
    '[.devices | to_entries[] | select(any(.value[]; .udid == $u)) | .key][0] // empty'
}

_sim_device_name() {
  xcrun simctl list devices -j | jq -r --arg u "$1" \
    '[.devices[][] | select(.udid == $u) | .name][0] // empty'
}

_sim_runtime_stamp() {
  local rt=$1 bv
  bv=$(xcrun simctl list runtimes -j | jq -r --arg id "$rt" \
    '[.runtimes[] | select(.identifier == $id) | .buildversion][0] // empty')
  [[ -n $bv ]] || return 1
  print -r -- "$rt $bv"
}

_sim_set_of_udid() {
  [[ -f $SIM_SET_PIN ]] || return 0
  jq -r --arg u "$1" '
    [to_entries[] | select(.key != "sets" and (.value | type == "object"))
     | .key as $k | .value | to_entries[] | select(.value == $u) | $k][0] // empty
  ' "$SIM_SET_PIN" 2>/dev/null || true
}

# --- Simulator sets ---

# Plain name for <set> <device type id>: "iPhone 17" for set 1, "iPhone 17 (n)" for set n > 1.
sim_set_name() {
  local set=$1 type=$2 base
  [[ $set =~ '^[1-9][0-9]*$' ]] || { print -u2 "sim_set_name: invalid set: $set"; return 1; }
  base=$(xcrun simctl list devicetypes -j | jq -r --arg id "$type" \
    '[.devicetypes[] | select(.identifier == $id) | .name][0] // empty')
  [[ -n $base ]] || { print -u2 "sim_set_name: unknown device type: $type"; return 1; }
  if (( set == 1 )); then
    print -r -- "$base"
  else
    print -r -- "$base ($set)"
  fi
}

# Claims one free simulator set for the life of this shell (sets SIM_SET and SIM_SET_FD).
# Must be called directly (not in a subshell). Calling it twice in one shell is a no-op.
sim_set_claim() {
  [[ -n ${SIM_SET:-} ]] && return 0
  local sets n waited=0
  local -a candidates=()
  if [[ -n ${PLAIN_SIM_SET:-} ]]; then
    [[ $PLAIN_SIM_SET =~ '^[1-9][0-9]*$' ]] || {
      print -u2 "sim_set_claim: PLAIN_SIM_SET must be a positive integer: $PLAIN_SIM_SET"
      return 1
    }
    candidates=($PLAIN_SIM_SET)
  else
    if [[ -n ${PLAIN_SIM_SETS:-} ]]; then
      [[ $PLAIN_SIM_SETS =~ '^[1-9][0-9]*$' ]] || {
        print -u2 "sim_set_claim: PLAIN_SIM_SETS must be a positive integer: $PLAIN_SIM_SETS"
        return 1
      }
      sets=$PLAIN_SIM_SETS
    else
      sets=$(_sim_set_pin_sets)
    fi
    for (( n = 1; n <= sets; n++ )); do candidates+=($n); done
  fi

  local deadline=$(( EPOCHSECONDS + 21600 )) f
  while true; do
    for n in $candidates; do
      [[ -n ${SIM_SET_EXTRA_FDS[$n]:-} ]] && continue
      f="/tmp/plain-simset-$n.lock"
      { [[ -e $f ]] || : >>$f; } 2>/dev/null || true
      if zsystem flock -t 0 -f SIM_SET_FD "$f" 2>/dev/null; then
        SIM_SET=$n
        return 0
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
  [[ $n =~ '^[1-9][0-9]*$' ]] || { print -u2 "sim_set_claim_extra: invalid set: $n"; return 1; }
  [[ ${SIM_SET:-} == $n || -n ${SIM_SET_EXTRA_FDS[$n]:-} ]] && return 0

  local deadline=$(( EPOCHSECONDS + 21600 )) waited=0 fd f="/tmp/plain-simset-$n.lock"
  while true; do
    { [[ -e $f ]] || : >>$f; } 2>/dev/null || true
    if zsystem flock -t 0 -f fd "$f" 2>/dev/null; then
      SIM_SET_EXTRA_FDS[$n]=$fd
      return 0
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
  [[ $set =~ '^[1-9][0-9]*$' ]] || { print -u2 "sim_set_device_in: invalid set: $set"; return 1; }
  if [[ ${SIM_SET:-} != $set && -z ${SIM_SET_EXTRA_FDS[$set]:-} ]]; then
    print -u2 "sim_set_device_in: set $set is not claimed (call sim_set_claim first)"
    return 1
  fi

  local name devices_json pinned pinned_info p_rt p_avail p_type p_name found udid u
  name=$(sim_set_name "$set" "$type") || return 1
  [[ $name != plain-* ]] || { print -u2 "sim_set_device_in: refusing plain-* name: $name"; return 1; }
  devices_json=$(xcrun simctl list devices -j) || return 1

  # (i) Pinned UDID for [set][type], if available on the requested runtime.
  pinned=$(_sim_set_pin_get "$set" "$type")
  if [[ -n $pinned ]]; then
    pinned_info=$(jq -r --arg u "$pinned" '
      [.devices | to_entries[] | .key as $rt | .value[] | select(.udid == $u)
       | [$rt, (.isAvailable | tostring), (.deviceTypeIdentifier // ""), (.name // "")] | join("\u001f")][0] // empty
    ' <<<"$devices_json")
    if [[ -n $pinned_info ]]; then
      IFS=$'\x1f' read -r p_rt p_avail p_type p_name <<<"$pinned_info"
      if [[ $p_avail == true && $p_rt == $runtime && $p_name != plain-* && ( -z $p_type || $p_type == $type ) ]]; then
        print -r -- "$pinned"
        return 0
      fi
      if [[ $p_avail != true && $p_name != plain-* ]]; then
        xcrun simctl shutdown "$pinned" 2>/dev/null || true
        xcrun simctl delete "$pinned" 2>/dev/null || true
      fi
    fi
  fi

  # (ii) Available device with exact name, type and runtime (adopts Xcode's stock devices as set 1).
  found=$(jq -r --arg n "$name" --arg t "$type" --arg rt "$runtime" '
    [(.devices[$rt] // [])[]
     | select(.name == $n and (.name | startswith("plain-") | not)
              and .deviceTypeIdentifier == $t and .isAvailable == true)
     | .udid][0] // empty
  ' <<<"$devices_json")
  if [[ -n $found ]]; then
    _sim_set_pin_put "$set" "$type" "$found" || return 1
    print -r -- "$found"
    return 0
  fi

  # Unavailable (runtime gone) device with the same name: remove before recreating.
  local -a stale=()
  stale=(${(f)"$(jq -r --arg n "$name" --arg t "$type" '
    .devices[][]
    | select(.name == $n and (.name | startswith("plain-") | not)
             and (.deviceTypeIdentifier == $t or .deviceTypeIdentifier == null)
             and .isAvailable != true)
    | .udid
  ' <<<"$devices_json")"})
  for u in $stale; do
    [[ -n $u && $u != ${pinned:-} ]] || continue
    xcrun simctl shutdown "$u" 2>/dev/null || true
    xcrun simctl delete "$u" 2>/dev/null || true
  done

  # (iii) Create and pin.
  udid=$(xcrun simctl create "$name" "$type" "$runtime") || return 1
  _sim_set_pin_put "$set" "$type" "$udid" || return 1
  print -r -- "$udid"
}

# Prints the udid of the claimed set's device for <device type id> <runtime id>.
sim_set_device() {
  [[ -n ${SIM_SET:-} ]] || { print -u2 "sim_set_device: call sim_set_claim first"; return 1; }
  sim_set_device_in "$SIM_SET" "$1" "$2"
}

# Makes <udid>'s saved clean copy (plain-clean/) after first-boot setup and quiet-daemon pruning.
sim_set_prime() {
  local udid=$1
  [[ -n $udid && $udid =~ '^[0-9A-Fa-f-]+$' && -d $SIM_SET_DEVICES/$udid ]] || {
    print -u2 "sim_set_prime: invalid simulator udid: $udid"
    return 1
  }
  local devdir=$SIM_SET_DEVICES/$udid
  rm -f "$devdir/plain-clean-ready"

  local runtime stamp
  runtime=$(_sim_device_runtime "$udid")
  [[ -n $runtime ]] || { print -u2 "sim_set_prime: simulator $udid not found"; return 1; }
  stamp=$(_sim_runtime_stamp "$runtime") || { print -u2 "sim_set_prime: runtime $runtime not found"; return 1; }

  xcrun simctl shutdown "$udid" 2>/dev/null || true
  xcrun simctl erase "$udid" || return 1
  if ! xcrun simctl boot "$udid" || ! with_timeout 900 xcrun simctl bootstatus "$udid" -b >/dev/null; then
    xcrun simctl shutdown "$udid" 2>/dev/null || true
    return 1
  fi
  # The first boot keeps setting up for a while after bootstatus returns.
  sleep 60

  # Background daemons no job needs (SIM_QUIET_LABELS): off in the clean copy and every restore.
  local l id posters
  for l in $SIM_QUIET_LABELS; do
    xcrun simctl spawn "$udid" launchctl disable "system/$l" >/dev/null 2>&1 || true
  done
  # The wallpaper ("poster") extensions: in the 27.2 runtime PosterBoard keeps relaunching them
  # (MercuryPoster, GradientPoster, CollectionsPoster, AegirPoster...), about 3 cores in all on
  # a booted simulator. pluginkit -e ignore turns them off; the choice survives reboots and
  # restores. PosterBoard itself, SpringBoard and the Home Screen stay.
  posters=$(xcrun simctl spawn "$udid" pluginkit -m -A 2>/dev/null | { grep -i poster || true; } | sed -E 's/^[^A-Za-z]*//; s/\(.*//') || posters=""
  for id in ${(f)posters}; do
    [[ -n $id ]] || continue
    xcrun simctl spawn "$udid" pluginkit -e ignore -i "$id" >/dev/null 2>&1 || true
  done
  # What took, kept beside the clean copy for a reader (a label a later runtime renamed is skipped).
  { xcrun simctl spawn "$udid" launchctl print-disabled system 2>/dev/null | grep -F "=> disabled" || true; } \
    >"$devdir/plain-clean-disabled.txt"

  xcrun simctl shutdown "$udid" || return 1
  # Xcode 27.2 release notes: cloning a 27.2 device can fail on the permissions of these files; the
  # documented workaround removes them from the source device.
  find "$devdir/data" -name "*.sb-????????-??????" -delete 2>/dev/null || true

  if ! rm -rf "$devdir/plain-clean" || ! cp -cR "$devdir/data" "$devdir/plain-clean"; then
    rm -rf "$devdir/plain-clean" "$devdir/plain-clean-ready" 2>/dev/null || true
    return 1
  fi
  if ! print -r -- "$stamp" >"$devdir/plain-clean-ready"; then
    rm -f "$devdir/plain-clean-ready" 2>/dev/null || true
    return 1
  fi
}

# Resets <udid> (<runtime id>) before a job boots it: restores its saved clean copy (priming once
# per runtime build), or erases when PLAIN_SIM_RESET=erase, under 25 GB free, or on restore error.
sim_set_reset() {
  local udid=$1 runtime=$2
  [[ -n $udid && $udid =~ '^[0-9A-Fa-f-]+$' && -d $SIM_SET_DEVICES/$udid ]] || {
    print -u2 "sim_set_reset: invalid simulator udid: $udid"
    return 1
  }
  (( ${SIM_SET_USED[(Ie)$udid]} )) || SIM_SET_USED+=($udid)

  local mode=${PLAIN_SIM_RESET:-restore}
  [[ $mode == (restore|erase) ]] || {
    print -u2 "sim_set_reset: PLAIN_SIM_RESET must be restore or erase (got $mode)"
    return 1
  }

  local start=$EPOCHSECONDS
  local devdir=$SIM_SET_DEVICES/$udid
  local name set_num
  name=$(_sim_device_name "$udid")
  [[ -n $name ]] || name=$udid
  set_num=$(_sim_set_of_udid "$udid")
  [[ -n $set_num ]] || set_num=${SIM_SET:-?}

  xcrun simctl shutdown "$udid" 2>/dev/null || true

  local used_mode=$mode
  if [[ $used_mode == restore ]]; then
    local stamp ready=""
    stamp=$(_sim_runtime_stamp "$runtime") || {
      print -u2 "sim_set_reset: unknown runtime $runtime"
      return 1
    }
    if [[ -f $devdir/plain-clean-ready ]]; then
      ready=$(<"$devdir/plain-clean-ready")
    fi
    if [[ ! -d $devdir/plain-clean || $ready != $stamp ]]; then
      local free_kb
      free_kb=$(df -k "$SIM_SET_DEVICES" | awk 'NR == 2 { print $4 }')
      if (( ${free_kb:-0} < 25 * 1024 * 1024 )); then
        print -u2 "sim-set: $name: erase (under 25 GB free)"
        used_mode=erase
      else
        if ! sim_set_prime "$udid"; then
          print -u2 "sim-set: $name: prime failed; erase for this job"
          rm -rf "$devdir/plain-clean" "$devdir/plain-clean-ready" 2>/dev/null || true
          xcrun simctl shutdown "$udid" 2>/dev/null || true
          used_mode=erase
        fi
      fi
    fi
    if [[ $used_mode == restore ]]; then
      local err=""
      if ! err=$( { rm -rf "$devdir/data" && cp -cR "$devdir/plain-clean" "$devdir/data"; } 2>&1 ); then
        print -u2 "sim-set: $name: restore copy failed (${err:-error}); erasing and dropping clean copy"
        rm -rf "$devdir/plain-clean" "$devdir/plain-clean-ready" 2>/dev/null || true
        used_mode=erase
      fi
    fi
  fi

  if [[ $used_mode == erase ]]; then
    xcrun simctl erase "$udid" || return 1
  fi

  print -u2 "sim-set: $name (set $set_num): reset by $used_mode in $(( EPOCHSECONDS - start )) s"
}

# Shuts down every device this shell reset in this job (for EXIT traps). Never deletes.
sim_set_release_devices() {
  (( ${+SIM_SET_USED} )) || return 0
  local u
  for u in $SIM_SET_USED; do
    [[ -n $u ]] && { xcrun simctl shutdown "$u" 2>/dev/null || true; }
  done
  return 0
}
