#!/bin/zsh
# Tests for how a job leaves its simulators and finds them (scripts/lib/sim.zsh: sim_set_reset,
# sim_set_release_devices and the clean mark), with a stand-in for simctl and device folders in a temp
# folder. No simulator, no lock in /tmp, nothing outside the temp folder.
#   zsh scripts/lib/sim-test.zsh     (scripts/check.sh --lint runs it)
# PLAIN_SIM_UNDER_TEST=<file> tests another copy of the library. Exit status: 0 when all pass.
set -uo pipefail
setopt null_glob
lib=${PLAIN_SIM_UNDER_TEST:-${0:A:h}/sim.zsh}
T=$(mktemp -d -t plain-sim-test) || exit 2
T=${T:A}
trap 'chmod -R u+w $T 2>/dev/null; rm -rf $T' EXIT
export HOME=$T/home PATH=$T/bin:$PATH
devs=$HOME/Library/Developer/CoreSimulator/Devices rt=rt.27 A=AAAAAAAA-0000-0000-0000-000000000001 B=BBBBBBBB-0000-0000-0000-000000000002
mkdir -p $T/bin $T/state $devs
# simctl over $T/state/<udid> (its state) and <udid>.used (when it was last used, a counter here; none
# while no-used exists). Each boot, shutdown and erase is in $T/calls. A boot writes into data/, as a
# real one does, and notes in marks a mark it finds there; a shutdown notes one in late.
cat >$T/bin/xcrun <<END
#!/bin/zsh
S=$T/state D=$devs; shift
case \$1 in
  list) case \$2 in
    devices) o=""; for f in \$S/*-*(N); do u=\${f:t}; [[ \$u == *.* ]] && continue; l=""; [[ -e $T/no-used ]] || l=",\"lastUsedAt\":\"\$(<\$S/\$u.used)\""
      o+="\${o:+,}{\"udid\":\"\$u\",\"name\":\"n-\${u[1]}\",\"state\":\"\$(<\$f)\"\$l}"; done; print "{\"devices\":{\"$rt\":[\$o]}}" ;;
    runtimes) print "{\"runtimes\":[{\"identifier\":\"$rt\",\"buildversion\":\"\$(<$T/build)\"}]}" ;;
  esac ;;
  boot) print "boot \$2" >>$T/calls; [[ -e \$D/\$2/data/.plain-clean-now ]] && print \$2 >>$T/marks
    print Booted >\$S/\$2; print \$(( \$(<\$S/\$2.used) + 1 )) >\$S/\$2.used; mkdir -p \$D/\$2/data; print junk >\$D/\$2/data/junk ;;
  bootstatus) ;;
  shutdown) print "shutdown \$2" >>$T/calls; for m in \$D/*/data/.plain-clean-now(N); do print \$2 >>$T/late; done; print Shutdown >\$S/\$2 ;;
  erase) print "erase \$2" >>$T/calls; [[ \$(<\$S/\$2) == Shutdown ]] || exit 1; rm -rf \$D/\$2/data; mkdir \$D/\$2/data ;;
esac
END
chmod +x $T/bin/xcrun
fails=0 checks=0
check() { local what=$1; shift; (( checks++ )); if eval "$*"; then print "  ok   $what"; else (( fails++ )); print "  FAIL $what"; [[ -s $T/err ]] && sed 's/^/       /' $T/err; fi; }
# Fresh devices A and B, shut down, with junk in data/ and a clean copy of this runtime build.
fresh() {
  rm -rf $devs/* $T/state/* $T/no-used $T/marks $T/late $T/calls; : >$T/calls; print 1 >$T/build
  local u; for u in $A $B; do
    mkdir -p $devs/$u/data $devs/$u/plain-clean; print clean >$devs/$u/plain-clean/state; print junk >$devs/$u/data/junk
    print "$rt 1" >$devs/$u/plain-clean-ready; print Shutdown >$T/state/$u; print 1 >$T/state/$u.used
  done
}
# A job in a shell of its own, as the scripts do it (errexit, the EXIT trap), running $1.
job() { zsh -c "set -euo pipefail; source $lib; SIM_SET=1; trap sim_set_release_devices EXIT; trap 'exit 143' TERM; $1" >$T/out 2>$T/err; }
clean() { [[ -e $devs/$1/data/state && ! -e $devs/$1/data/junk ]]; }
marked() { [[ -e $devs/$1/data/.plain-clean-now ]]; }
stages() { local d=($devs/$1/data.*(N)); print ${#d}; }
said() { grep -q -- "$1" $T/err; }
use="sim_set_reset $A $rt; [[ -e $devs/$A/data/state && ! -e $devs/$A/data/junk && ! -e $devs/$A/data/.plain-clean-now ]] || exit 9; sim_boot $A"

print "sim test: a job puts its device back"
fresh; job "$use"; r=$?
check "the first job resets the device and ends with 0" "(( r == 0 )) && said 'reset by restore'"
check "at its end the device is shut down, clean and marked" "[[ \$(<$T/state/$A) == Shutdown ]] && clean $A && marked $A"
check "no stage is left, and the clean copy has no mark" "[[ \$(stages $A) == 0 && ! -e $devs/$A/plain-clean/.plain-clean-now ]]"
check "a device the job did not use is not touched" "[[ -e $devs/$B/data/junk ]] && ! marked $B"
job "$use"; r=$?
check "the next job does not reset it again, and starts clean" "(( r == 0 )) && said 'clean since its last job' && ! said 'reset by'"
check "the mark was gone at every boot" "[[ ! -e $T/marks ]]"
check "and it is put back once more" "clean $A && marked $A"
job "$use; exit 7"; r=$?
check "a failing job's status stays, its device goes back" "(( r == 7 )) && clean $A && marked $A"
job "$use; kill -TERM \$\$; sleep 5"; r=$?
check "so with a job told to stop" "(( r == 143 )) && clean $A && marked $A"
job "sim_set_reset $A $rt; sim_boot $A; sim_set_reset $A $rt; [[ ! -e $devs/$A/data/junk ]] || exit 9"; r=$?
check "a second reset in one job is a real one" "(( r == 0 )) && said 'reset by restore'"

print "sim test: in doubt means reset"
doubt() { check "$1: it is reset, and starts clean" "(( r == 0 )) && said 'reset by restore' && ! said 'clean since'"; }
fresh; job "$use"; job "sim_set_reset $A $rt; kill -KILL \$\$"
check "killed before it boots anything: no mark" "! marked $A"
job "$use"; r=$?; doubt "after a killed job"
xcrun simctl boot $A; xcrun simctl shutdown $A; job "$use"; r=$?; doubt "booted and shut down by someone else"
xcrun simctl boot $A; job "$use"; r=$?; doubt "still booted by someone else"
rm -rf $devs/$A/data; mkdir $devs/$A/data; job "$use"; r=$?; doubt "its data replaced (an older copy of the scripts)"
print >$devs/$A/data/.plain-clean-now; job "$use"; r=$?; doubt "an empty mark"
rm $devs/$A/data/.plain-clean-now; mkdir -p $devs/$A/data/.plain-clean-now/x; job "$use"; r=$?; doubt "a mark that cannot be removed"
print 2 >$T/build; print "$rt 2" >$devs/$A/plain-clean-ready; job "$use"; r=$?; doubt "another runtime build"
: >$T/no-used; job "$use"; r=$?; doubt "simctl does not say when it was used"
check "it is put back all the same, without a mark" "clean $A && ! marked $A"
rm $T/no-used; job "$use"; : >$T/calls; PLAIN_SIM_RESET=erase job "sim_set_reset $A $rt; sim_boot $A"; r=$?
check "PLAIN_SIM_RESET=erase still erases" "(( r == 0 )) && said 'reset by erase' && grep -q 'erase $A' $T/calls"

print "sim test: what cannot be put back"
fresh; rm $devs/$A/plain-clean-ready; job "SIM_SET_USED=($A); SIM_SET_RUNTIMES[$A]=$rt; sim_boot $A"; r=$?
check "no clean copy: shut down, else as it was, unmarked" "(( r == 0 )) && [[ \$(<$T/state/$A) == Shutdown && -e $devs/$A/data/junk ]] && ! marked $A && ! grep -q erase $T/calls"
fresh; job "sim_set_reset $A $rt; sim_boot $A; sim_set_reset $B $rt; sim_boot $B; rm -rf $devs/$A/plain-clean; : >$devs/$A/plain-clean"; r=$?
check "one device's clean copy broken: the other goes back" "(( r == 0 )) && ! marked $A && clean $B && marked $B"
fresh; job "_sim_set_shutdown() { print Shutdown >$T/state/$A; [[ \$1 != $A ]]; }; sim_set_reset $B $rt; SIM_SET_USED+=($A); SIM_SET_RUNTIMES[$A]=$rt"; r=$?
check "not surely shut down: it is said, and nothing of it is touched" "(( r == 0 )) && said 'failed to shut down' && [[ -e $devs/$A/data/junk ]] && ! marked $A && marked $B"
fresh; job "$use; chmod 500 $devs/$A"; r=$?; chmod 700 $devs/$A
check "the copy fails: it is said, the status stays, no mark" "(( r == 0 )) && said 'was not put back' && ! marked $A && [[ -d $devs/$A/data && \$(stages $A) == 0 ]]"
job "$use"; r=$?; doubt "after that"
fresh; job "$use; sim_set_reset $B $rt; sim_boot $B"
check "both are shut down before either is put back" "[[ ! -e $T/late ]] && marked $A && marked $B"

print "sim tests: $(( checks - fails ))/$checks checks passed"
(( fails == 0 ))
