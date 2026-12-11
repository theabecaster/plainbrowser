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
  # alarm 0 would mean no limit at all: a limit already reached is 1 s.
  (( secs >= 1 )) || secs=1
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' $secs "$@"
}

# with_timeout for a command that starts others (a shell running xcodebuild): it runs in a
# process group of its own, and at the limit, when this is interrupted, or when the command ends
# with others of its group still running, the whole group gets TERM, then KILL 10 s later, and is
# waited for. Exit status: the command's, 142 at the limit.
with_timeout_group() {
  local secs=$1; shift
  (( secs >= 1 )) || secs=1
  perl -e '
    my $secs = shift;
    my $pid = fork() // die "fork: $!";
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV or die "exec: $!"; }
    my $ending = 0;
    my $end = sub {
      # Once: the first reason stands (a TERM just before the limit stays 143).
      return if $ending++;
      alarm 0;
      kill "TERM", -$pid;
      for (1 .. 100) { last if waitpid(-$pid, 1) == -1 && !kill(0, -$pid); select(undef, undef, undef, 0.1); }
      kill "KILL", -$pid;
      waitpid($pid, 0);
      exit $_[0];
    };
    $SIG{ALRM} = sub { $end->(142) };
    $SIG{TERM} = sub { $end->(143) };
    $SIG{INT} = sub { $end->(130) };
    alarm $secs;
    waitpid($pid, 0);
    my $status = ($? & 127) ? 128 + ($? & 127) : $? >> 8;
    alarm 0;
    # What the command left running in its group goes with it.
    $end->($status) if kill(0, -$pid);
    exit $status;
  ' $secs "$@"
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
  ' sim-template $name $type $runtime $make "$(functions with_timeout sim_quiet)" $SIM_QUIET_LABELS 2>/dev/null
}

# sim_quiet <booted udid> <launchd label>...: turns off what no job needs, for good (kept across
# boots and copied into clones). The labels (SIM_QUIET_LABELS) are background daemons, disabled in
# the simulator's launchd. The wallpaper ("poster") extensions: in the 27.2 runtime PosterBoard
# keeps relaunching them (MercuryPoster, GradientPoster, CollectionsPoster, AegirPoster...), about
# 3 cores in all on a booted simulator; pluginkit -e ignore turns them off. PosterBoard itself,
# SpringBoard and the Home Screen stay. Prints nothing; the effect is checked by the caller.
sim_quiet() {
  local udid=$1 l id; shift
  # Each one is optional: one that fails or hangs (60 s) is reported and the rest go on, also
  # under set -e.
  for l in $@; do
    with_timeout 60 xcrun simctl spawn $udid launchctl disable system/$l >/dev/null 2>&1 || print -u2 "sim: could not disable $l"
  done
  for id in ${(f)"$(with_timeout 60 xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -i poster | sed -E "s/^[^A-Za-z]*//; s/\(.*//" || true)"}; do
    with_timeout 60 xcrun simctl spawn $udid pluginkit -e ignore -i $id >/dev/null 2>&1 || print -u2 "sim: could not ignore $id"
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
  local udid=$1 rc=0
  xcrun simctl boot $udid 2>/dev/null || true
  if with_timeout 900 xcrun simctl bootstatus $udid -b >/dev/null || { rc=$?; false; }; then
    sim_quiet $udid $SIM_QUIET_LABELS
    print -u2 "sim: quieted: $(with_timeout 60 xcrun simctl spawn $udid launchctl print-disabled system 2>/dev/null | grep -c '=> disabled') launchd labels off, $(with_timeout 60 xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -i poster | grep -c '^-') of $(with_timeout 60 xcrun simctl spawn $udid pluginkit -m -A 2>/dev/null | grep -ci poster) poster extensions ignored"
  else
    print -u2 "sim: did not finish its first boot; left as created"
  fi
  with_timeout 300 xcrun simctl shutdown $udid 2>/dev/null || true
  # Interrupted (the step was cancelled): its status, for the caller to stop on.
  (( rc == 130 || rc == 143 )) && return $rc
  return 0
}

# sim_warm_screen_time <udid> <command...>: Screen Time's first answer on a new simulator, before
# the tests. Every web view asks Screen Time for the browser's settings with a synchronous XPC
# call (WebKit's Screen Time controller, on a Swift task: "Checking for a restrictions passcode",
# answered by ScreenTimeSettingsAgent). On a fresh simulator the agent answered its first request
# only after half a minute to 18 minutes (it waits on dasd, busy with first-boot work), and the
# 3 Swift task threads that waited were the whole cooperative pool of a 3-core runner, so every
# test of the process froze (lane ci-green, 2026-12-10, from the runners' simulator logs and a
# spindump). <command> is one test that loads a page in Plain's own web view; it exits 0 when the
# test passed, 1 when it ran and did not pass, 2 when it never ran (a setup or selection failure,
# which waiting can't fix). It runs again until it passes, each try at most 5 minutes in a process
# group of its own (with_timeout_group: no try outlives its limit) and all of them at most 25, so
# the wait ends when a page has loaded, never on a guess. Each try's log is $PLAIN_WARM_LOG, set
# here to build/warm-<try>.log. Returns 1 when no try passed (the caller says why and goes on),
# 3 when a try's apps could not be ended (the simulator is not fit for the tests). A warm-up that
# needed more than one try, or failed, says so (sim_warm_save), so its logs are kept.
# The simulator's own processes are not in the try's group: after a try that did not pass, the
# apps $PLAIN_WARM_APPS names (bundle ids; the UI warm-up's app and its test runner) are ended
# and checked gone before the next (sim_stop_apps); when that can't be confirmed the simulator
# restarts, and when the restart fails too no other try starts. The package warm-up's test host is xctest, which simctl can neither name nor end: after
# a try past its limit the simulator restarts. An interrupted try (130, 143) ends the warm-up
# with its status.
# Safari can't stand in: run 48536975700 opened a page in it and the agent never logged an answer
# in 25 minutes. Leaves the simulator booted; the time goes to stderr.
sim_warm_screen_time() {
  local udid=$1 start=$EPOCHSECONDS tries=0 rc left; shift
  mkdir -p build
  xcrun simctl boot $udid 2>/dev/null || true
  with_timeout 900 xcrun simctl bootstatus $udid -b >/dev/null || {
    rc=$?
    # Interrupted (the step was cancelled): its status, which the callers stop on.
    (( rc == 130 || rc == 143 )) && return $rc
    print -u2 "sim: the simulator did not boot"; sim_warm_save "the warm-up's simulator did not boot"; return 1
  }
  while (( EPOCHSECONDS - start < 1500 )); do
    (( ++tries ))
    rc=0
    PLAIN_WARM_LOG=$PWD/build/warm-$tries.log \
      with_timeout_group $(( left = 1500 - (EPOCHSECONDS - start), left < 1 ? 1 : left < 300 ? left : 300 )) "$@" \
      >/dev/null 2>&1 || rc=$?
    if (( rc == 0 )); then
      print -u2 "sim: a page loaded after $(( EPOCHSECONDS - start )) s ($tries tries): Screen Time answers"
      # ci.sh saves a run that says so before deleting it, and build/warm-save has the workflow
      # upload the failed tries' logs.
      (( tries == 1 )) || sim_warm_save "the warm-up needed $tries tries (build/warm-*.log)"
      return 0
    fi
    # Interrupted (the step was cancelled): no more tries.
    (( rc == 130 || rc == 143 )) && return $rc
    # The test never ran: no wait helps; the tests themselves say why.
    (( rc == 2 )) && { print -u2 "sim: the warm-up test did not run (build/warm-$tries.log)"; break; }
    # A try past its limit with no apps named (the package tests' xctest host, which simctl can't
    # end): the simulator restarts, which ends everything the try left in it.
    if (( rc == 142 )) && [[ -z ${PLAIN_WARM_APPS:-} ]] && ! sim_restart $udid $(( start + 1500 )); then
      print -u2 "sim: the simulator did not restart"
      sim_warm_save "the warm-up's simulator did not restart"
      return 3
    fi
    # A try's app still running would race the next one for the simulator. On a loaded runner it
    # may not end in 30 s (hosted run 48672294712): the simulator restarts then, which ends it;
    # only when that fails too do the tries stop.
    if ! sim_stop_apps $udid $(( start + 1500 )) ${=PLAIN_WARM_APPS:-}; then
      if ! sim_restart $udid $(( start + 1500 )); then
        print -u2 "sim: an app of try $tries may still be running and the simulator did not restart; no more tries"
        sim_warm_save "the warm-up could not end its apps"
        return 3
      fi
      print -u2 "sim: an app of try $tries did not end; the simulator restarted"
      sim_warm_save "the warm-up restarted the simulator to end try $tries's apps"
    fi
  done
  print -u2 "sim: no page loaded after $(( EPOCHSECONDS - start )) s ($tries tries)"
  sim_warm_save "no warm-up try passed (build/warm-*.log)"
  return 1
}

# sim_restart <udid> <deadline>: shuts the simulator down, sees it shut down, boots it and waits
# until it has booted, every step by <deadline> (epoch seconds). Fails when any step did not.
sim_restart() {
  local udid=$1 deadline=$2 state
  sim_left() { print -r -- $(( deadline - EPOCHSECONDS < 1 ? 1 : deadline - EPOCHSECONDS )); }
  with_timeout $(sim_left) xcrun simctl shutdown $udid >/dev/null 2>&1 || true
  state=$(with_timeout $(sim_left) xcrun simctl list devices -j 2>/dev/null \
    | jq -r --arg u $udid '.devices[][] | select(.udid == $u) | .state') || return 1
  [[ $state == Shutdown ]] || return 1
  (( EPOCHSECONDS < deadline )) || return 1
  with_timeout $(sim_left) xcrun simctl boot $udid >/dev/null 2>&1 || return 1
  with_timeout $(sim_left) xcrun simctl bootstatus $udid -b >/dev/null
}

# A warm-up whose logs explain something: a "ci-save:" line (ci.sh saves the run) and
# build/warm-save (the workflow uploads build/warm-*.log).
sim_warm_save() {
  print -u2 "ci-save: $1"
  print -r -- $1 >> build/warm-save
}

# sim_stop_apps <udid> <deadline> <bundle id...>: ends each app in the simulator and waits until
# launchd no longer lists it, all by <deadline> (epoch seconds) and each app within 30 s. Fails
# when one is still listed, or its listing could not be read, by then.
sim_stop_apps() {
  local udid=$1 deadline=$2 bundle end listed; shift 2
  for bundle in "$@"; do
    (( EPOCHSECONDS < deadline )) || return 1
    end=$(( EPOCHSECONDS + 30 < deadline ? EPOCHSECONDS + 30 : deadline ))
    with_timeout $(( end - EPOCHSECONDS )) xcrun simctl terminate $udid $bundle >/dev/null 2>&1 || true
    while (( EPOCHSECONDS < end )); do
      # Read whole, not into grep -q: under pipefail its early exit can fail the pipe on a match.
      if listed=$(with_timeout $(( end - EPOCHSECONDS > 10 ? 10 : end - EPOCHSECONDS )) \
          xcrun simctl spawn $udid launchctl list 2>/dev/null); then
        [[ $listed == *"UIKitApplication:${bundle}["* ]] || continue 2
      fi
      sleep 1
    done
    return 1
  done
}

# sim_prepare <udid>: a new simulator's first boot on a hosted runner, quieted (sim_boot_quiet),
# then booted again with the quiet choices in force. Fails only when interrupted (130, 143).
# sim_warm_screen_time comes after the build.
sim_prepare() {
  local rc=0
  sim_boot_quiet $1 || return $?
  xcrun simctl boot $1 2>/dev/null || true
  with_timeout 900 xcrun simctl bootstatus $1 -b >/dev/null || rc=$?
  (( rc == 130 || rc == 143 )) && return $rc
  (( rc == 0 )) || print -u2 "sim: the simulator did not boot"
  return 0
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
