# Sourced by the scripts that make simulators (test.sh, matrix.sh, the CI workflow). Not perf-gate.sh.
#
# A brand-new simulator spends its first boot setting itself up (data migration, wallpapers,
# widgets, the system apps' extensions), minutes of CPU on a loaded test Mac, and every script
# used to pay it for every simulator it made. sim_new instead clones a template: a simulator of
# the same device type and runtime, made once per Mac, booted once until that setup was done and
# shut down. A clone is a full copy of the template's data (APFS clones the files), so each job
# still gets its own, unshared device; only the post-setup starting point is shared, and nothing
# ever boots or changes the template after it is made.
#
# Templates are named plain-template-v1-<device type>-<runtime>, stay on the Mac on purpose, and
# are made or rebuilt under /tmp/plain-sim-template.lock, so two jobs never make the same one.
# A template whose runtime is gone (an Xcode update) is deleted and made again. With under 25 GB
# free on the disk no new template is made (about 2 GB each). PLAIN_SIM_TEMPLATES=0
# skips templates and creates every simulator from scratch, as before.

zmodload zsh/datetime 2>/dev/null

# The udid of the simulator with this exact name, or nothing.
sim_udid() {
  xcrun simctl list devices -j | jq -r --arg n "$1" '[.devices[][] | select(.name == $n)][0].udid // empty'
}

# Runs a command with a time limit (seconds). macOS has no `timeout`; the alarm survives exec.
with_timeout() {
  local secs=$1; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' $secs "$@"
}

# The template for <device type id> <runtime id>, made when missing or broken. Prints its udid,
# or nothing when it can't be made (the caller then creates the simulator from scratch).
sim_template() {
  local type=$1 runtime=$2 name
  name=plain-template-v1-${type##*.}-${runtime##*.}
  /usr/bin/lockf -k -t 900 /tmp/plain-sim-template.lock zsh -c '
    set -u
    name=$1 type=$2 runtime=$3
    devices=~/Library/Developer/CoreSimulator/Devices
    # Every simulator with this name: "<udid> <usable>", usable = available, shut down, marked ready.
    good="" bad=()
    while read -r u usable; do
      [[ -z $u ]] && continue
      if [[ -z $good && $usable == true && -f $devices/$u/plain-template-ready ]]; then good=$u; else bad+=$u; fi
    done < <(xcrun simctl list devices -j | jq -r --arg n $name "
      .devices[][] | select(.name == \$n) | \"\(.udid) \(.isAvailable == true and .state == \"Shutdown\")\"")
    # Unavailable, half made (no marker), left booted by a killed job, or a second copy: remove
    # it first, whatever happens next.
    for u in $bad; do xcrun simctl shutdown $u 2>/dev/null; xcrun simctl delete $u 2>/dev/null; done
    [[ -n $good ]] && { print -r -- $good; exit 0; }
    # A template takes about 2 GB. Below 25 GB free, make none (the caller creates the simulator
    # from scratch): a full disk would break every job on the Mac.
    free_kb=$(df -k $devices | awk "NR == 2 { print \$4 }")
    (( ${free_kb:-0} > 25 * 1024 * 1024 )) || exit 1
    udid=$(xcrun simctl create $name $type $runtime) || exit 1
    if ! xcrun simctl boot $udid || ! perl -e "alarm 900; exec @ARGV" xcrun simctl bootstatus $udid -b >/dev/null; then
      xcrun simctl shutdown $udid 2>/dev/null; xcrun simctl delete $udid 2>/dev/null; exit 1
    fi
    # The first boot keeps setting up for a while after bootstatus returns.
    sleep 60
    xcrun simctl shutdown $udid || { xcrun simctl delete $udid 2>/dev/null; exit 1; }
    touch ~/Library/Developer/CoreSimulator/Devices/$udid/plain-template-ready
    print -r -- $udid
  ' sim-template $name $type $runtime 2>/dev/null
}

# Makes simulator <name> (<device type id> <runtime id>), a clone of its template when it can be,
# and prints its udid. Never boots it. The name must start with plain-.
sim_new() {
  local name=$1 type=$2 runtime=$3 template udid
  [[ $name == plain-* && $name != plain-template-* ]] || { print -u2 "sim_new: $name is not a plain-* name"; return 1; }
  if [[ ${PLAIN_SIM_TEMPLATES:-1} != 0 ]] && template=$(sim_template $type $runtime) && [[ -n $template ]]; then
    # Clone under the template lock: the template is never read while it is being remade.
    if udid=$(/usr/bin/lockf -k -t 900 /tmp/plain-sim-template.lock xcrun simctl clone $template $name 2>/dev/null) && [[ -n $udid ]]; then
      sim_test_keyboard $udid
      print -r -- $udid
      return 0
    fi
  fi
  udid=$(xcrun simctl create $name $type $runtime) || return 1
  sim_test_keyboard $udid
  print -r -- $udid
}

# The keyboard a UI test types on stays the software keyboard. XCUITest's typing reaches a
# simulator as hardware key events, and iOS then minimizes the software keyboard to the iPad's
# shortcuts bar; that bar's glass animations can lose their UIKit stop callbacks, and XCUITest
# then waits 60 s before every later step (docs/decisions.md, "UI test idle stalls"). This turns
# off the keyboard setting that minimizes it (com.apple.Preferences AutomaticMinimizationEnabled)
# in this simulator's own preferences only, never the Mac's or Simulator.app's; only plain-*
# simulators come through sim_new and sim_boot. Before the first boot it goes into the plist,
# which a clone of a template that finished its setup keeps; a simulator whose first boot still
# sets itself up loses that copy, so sim_boot writes it again from inside once booted.
sim_test_keyboard() {
  # plutil, not `defaults write <path>`: the Mac's preferences daemon writes nothing at a path
  # inside a simulator.
  local file=~/Library/Developer/CoreSimulator/Devices/$1/data/Library/Preferences/com.apple.Preferences.plist
  mkdir -p ${file:h} || return 1
  [[ -f $file ]] || plutil -create binary1 $file || return 1
  plutil -replace AutomaticMinimizationEnabled -bool NO $file
}

# Boots <udid> and waits until it has finished booting (at most 10 minutes). A plain-*
# simulator gets the UI tests' keyboard setting (sim_test_keyboard) from inside, too.
sim_boot() {
  xcrun simctl boot $1 2>/dev/null || true
  with_timeout 600 xcrun simctl bootstatus $1 >/dev/null || return 1
  local name=$(xcrun simctl list devices -j | jq -r --arg u $1 '[.devices[][] | select(.udid == $u)][0].name // empty')
  if [[ $name == plain-* && $name != plain-template-* ]]; then
    xcrun simctl spawn $1 defaults write com.apple.Preferences AutomaticMinimizationEnabled -bool false
  fi
}
