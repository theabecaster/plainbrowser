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
# Templates are named plain-template-v3-<device type>-<runtime>, stay on the Mac on purpose, and
# are made or rebuilt under /tmp/plain-sim-template.lock, so two jobs never make the same one.
# A template whose runtime is gone (an Xcode update) is deleted and made again. With under 25 GB
# free on the disk no new template is made (about 2 GB each). PLAIN_SIM_TEMPLATES=0
# skips templates and creates every simulator from scratch, as before; PLAIN_SIM_QUIET=1 then
# quiets each new one as a template is (sim_create_quiet: the hosted CI runners).
#
# v2 and v3 (2026-12-06; v3 adds the wallpaper extensions, so a v2 made before them is never
# reused): before it is shut down, the template disables the background daemons below in
# its launchd (`launchctl disable`, kept across boots and copied into every clone). A booted
# simulator otherwise runs Apple Intelligence, Siri, Fitness and photo analysis work at 40-75%
# CPU each, which loads a shared test Mac and every other lane's job on it. Plain and its tests use
# none of them. It also turns off the wallpaper (poster) extensions, which the 27.2 runtime keeps
# relaunching (about 3 cores per booted simulator, measured 2026-12-06: 178 CPU-seconds per
# minute of an idle booted simulator before, 8 after). Apple Intelligence is fixed by
# -PlainAIAvailability in isolated runs and the summaries are scripted; Spotlight, App Intents
# (siriactionsd), translation, the keyboard, the model catalog and PosterBoard itself stay on.
# Where a v3 template can't be made (under 25 GB free), an existing v1 template is still cloned. docs/development.md, "Simulators".
SIM_TEMPLATE_VERSION=v3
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
  local type=$1 runtime=$2 u
  u=$(sim_template_of $SIM_TEMPLATE_VERSION 1 $type $runtime)
  # No v3 (low disk): a v1 template that is already there, never a new one.
  [[ -z $u && $SIM_TEMPLATE_VERSION != v1 ]] && u=$(sim_template_of v1 0 $type $runtime)
  print -r -- $u
}

# $1 version, $2 make (1: make it when missing, 0: only use one that is there), $3 type, $4 runtime.
sim_template_of() {
  local version=$1 make=$2 type=$3 runtime=$4 name
  name=plain-template-$version-${type##*.}-${runtime##*.}
  /usr/bin/lockf -k -t 900 /tmp/plain-sim-template.lock zsh -c '
    set -u
    name=$1 type=$2 runtime=$3 make=$4 quietfn=$5; shift 5; quiet=($@)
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
    (( make )) || exit 1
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
    # Off in the template and so in every clone (sim_quiet).
    eval "$quietfn"
    sim_quiet $udid $quiet
    # What took, kept beside the template for a reader (a label a later runtime renamed is skipped).
    xcrun simctl spawn $udid launchctl print-disabled system 2>/dev/null | grep -F "=> disabled" \
      >$devices/$udid/plain-template-disabled.txt
    xcrun simctl shutdown $udid || { xcrun simctl delete $udid 2>/dev/null; exit 1; }
    # Xcode 27.2 release notes: cloning a 27.2 device can fail on the permissions of these files; the
    # documented workaround removes them from the source device.
    find $devices/$udid/data -name "*.sb-????????-??????" -delete 2>/dev/null
    touch ~/Library/Developer/CoreSimulator/Devices/$udid/plain-template-ready
    print -r -- $udid
  ' sim-template $name $type $runtime $make "$(functions sim_quiet)" $SIM_QUIET_LABELS 2>/dev/null
}

# sim_quiet <booted udid> <launchd label>...: turns off what no job needs, for good (kept across
# boots and copied into clones). The labels (SIM_QUIET_LABELS) are background daemons, disabled in
# the simulator's launchd. The wallpaper ("poster") extensions: in the 27.2 runtime PosterBoard
# keeps relaunching them (MercuryPoster, GradientPoster, CollectionsPoster, AegirPoster...), about
# 3 cores in all on a booted simulator; pluginkit -e ignore turns them off. PosterBoard itself,
# SpringBoard and the Home Screen stay. Prints nothing; the effect is checked by the caller.
sim_quiet() {
  local udid=$1 l id; shift
  # Each one is optional: one that fails is reported and the rest go on, also under set -e.
  for l in $@; do
    xcrun simctl spawn $udid launchctl disable system/$l >/dev/null 2>&1 || print -u2 "sim: could not disable $l"
  done
  for id in ${(f)"$(xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -i poster | sed -E "s/^[^A-Za-z]*//; s/\(.*//" || true)"}; do
    xcrun simctl spawn $udid pluginkit -e ignore -i $id >/dev/null 2>&1 || print -u2 "sim: could not ignore $id"
  done
}

# A new simulator made from scratch (no template: PLAIN_SIM_TEMPLATES=0, or none could be made),
# quieted as a template is when PLAIN_SIM_QUIET=1 (sim_boot_quiet). For a throwaway machine that
# keeps no template, such as a hosted CI runner.
sim_create_quiet() {
  setopt localoptions localtraps
  local name=$1 type=$2 runtime=$3 udid
  udid=$(xcrun simctl create $name $type $runtime) || return 1
  if [[ ${PLAIN_SIM_QUIET:-0} == 1 ]]; then
    # Stopped during the first boot: the caller never gets the simulator's id, so it goes here.
    trap "xcrun simctl shutdown $udid >/dev/null 2>&1; xcrun simctl delete $udid >/dev/null 2>&1; return 130" INT TERM
    sim_boot_quiet $udid
  fi
  print -r -- $udid
}

# sim_boot_quiet <udid>: boots a new simulator once, turns off what no job needs (sim_quiet, as
# in a template) and shuts it down; the choices hold from its next boot. On a 3-core hosted runner
# the wallpaper extensions alone took about 3 cores. Its counts go to stderr, for the log.
sim_boot_quiet() {
  local udid=$1
  xcrun simctl boot $udid 2>/dev/null || true
  if with_timeout 900 xcrun simctl bootstatus $udid -b >/dev/null; then
    sim_quiet $udid $SIM_QUIET_LABELS
    print -u2 "sim: quieted: $(xcrun simctl spawn $udid launchctl print-disabled system 2>/dev/null | grep -c '=> disabled') launchd labels off, $(xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -i poster | grep -c '^-') of $(xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -ci poster) poster extensions ignored"
  else
    print -u2 "sim: did not finish its first boot; left as created"
  fi
  xcrun simctl shutdown $udid 2>/dev/null || true
}

# sim_warm_screen_time <udid>: boots the simulator and leaves it booted with Screen Time ready to
# answer. Every web view asks Screen Time for the browser's settings with a synchronous XPC call
# (WebKit's Screen Time controller, on a Swift task: "Checking for a restrictions passcode",
# answered by ScreenTimeSettingsAgent). On a fresh simulator the agent answered its first request
# only after half a minute to 18 minutes (it waits on dasd, busy with first-boot work), and the 3 Swift task
# threads that waited were the whole cooperative pool of a 3-core runner, so every test of the
# process froze (lane ci-green, 2026-12-10, from the runners' simulator logs and a spindump).
# Safari's web view asks the same way, so a page opened in Safari takes that wait here, before
# any test: done when the agent has answered once ("Fetched settings"). Safari launched with no
# page never asks (run 48507170235: no answer in 45 minutes). Prints how long it took to stderr.
sim_warm_screen_time() {
  local udid=$1 start=$EPOCHSECONDS ready=0
  xcrun simctl boot $udid 2>/dev/null || true
  with_timeout 900 xcrun simctl bootstatus $udid -b >/dev/null || { print -u2 "sim: the simulator did not boot"; return 1; }
  # A closed port: the page fails at once, but its web view has asked Screen Time first.
  with_timeout 60 xcrun simctl openurl $udid "http://127.0.0.1:9/" >/dev/null 2>&1 || true
  # At most 25 minutes: the longest first answer seen was 18.
  while (( EPOCHSECONDS - start < 1500 )); do
    # Each look bounded too, so a stuck log service can't outlast the deadline.
    if with_timeout 120 xcrun simctl spawn $udid log show --last 30m --style compact \
        --predicate 'process == "ScreenTimeSettingsAgent" AND eventMessage CONTAINS "Fetched settings"' 2>/dev/null \
        | grep -F 'Fetched settings' >/dev/null; then
      # Not grep -q: it stops reading at the first match, and under pipefail log's broken pipe
      # would then make a found answer count as none.
      ready=1; break
    fi
    sleep 15
  done
  with_timeout 60 xcrun simctl terminate $udid com.apple.mobilesafari >/dev/null 2>&1 || true
  if (( ready )); then
    print -u2 "sim: Screen Time answered after $(( EPOCHSECONDS - start )) s"
  else
    print -u2 "sim: Screen Time had not answered after $(( EPOCHSECONDS - start )) s; going on"
  fi
}

# sim_prepare <udid>: what a new simulator on a hosted runner needs before its tests: its first
# boot and sim_boot_quiet, then sim_warm_screen_time. Leaves it booted.
sim_prepare() {
  sim_boot_quiet $1
  sim_warm_screen_time $1
}

# Makes simulator <name> (<device type id> <runtime id>), a clone of its template when it can be,
# and prints its udid. Never boots it. The name must start with plain-.
sim_new() {
  local name=$1 type=$2 runtime=$3 template udid
  [[ $name == plain-* && $name != plain-template-* ]] || { print -u2 "sim_new: $name is not a plain-* name"; return 1; }
  if [[ ${PLAIN_SIM_TEMPLATES:-1} != 0 ]] && template=$(sim_template $type $runtime) && [[ -n $template ]]; then
    # Clone under the template lock: the template is never read while it is being remade.
    if udid=$(/usr/bin/lockf -k -t 900 /tmp/plain-sim-template.lock xcrun simctl clone $template $name 2>/dev/null) && [[ -n $udid ]]; then
      print -r -- $udid
      return 0
    fi
  fi
  sim_create_quiet $name $type $runtime
}

# Boots <udid> and waits until it has finished booting (at most 10 minutes).
sim_boot() {
  xcrun simctl boot $1 2>/dev/null || true
  with_timeout 600 xcrun simctl bootstatus $1 >/dev/null
}
