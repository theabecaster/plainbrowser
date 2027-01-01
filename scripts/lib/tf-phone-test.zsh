#!/bin/zsh
# Tests of `scripts/tf.sh phone` and `tf.sh status` in a made-up repository, with a stand-in gh and a
# stand-in phone: no network, no phone, no queue. scripts/check.sh --lint runs it (about 10 s).
set -uo pipefail
here=${0:A:h}
T=$(mktemp -d -t tf-phone-test) || exit 2
T=${T:A}
trap 'rm -rf -- "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null T
bad=0
check() { if eval "$2"; then print "  ok   $1"; else print "  FAIL $1"; bad=1; fi; }
mkdir -p $T/bin $T/repo/scripts/lib
cp $here/../tf.sh $T/repo/scripts/
cp $here/common.zsh $here/phone-gate.zsh $here/tf_rules.py $here/help_build.py $T/repo/scripts/lib/
cat > $T/bin/gh <<'GH'
#!/bin/zsh
print -r -- "$*" >> $T/calls
case "$*" in
  *"/runs?"*"status=completed"*) print ${TF_LAST:-success} ;;
  *"/status "*) print none ;;
esac
GH
chmod +x $T/bin/gh
path=($T/bin $path)
git init -q --bare -b dev $T/origin.git
cd $T/repo
git init -q -b dev
git add -A
git -c user.name=T -c user.email=t@t.invalid commit -qm start
git tag tf/2612010001
git tag tf/9
git remote add origin $T/origin.git
git push -q --tags origin dev

phone() {  # phone <stand-in check>: the call that posts the result, and the exit code in $rc
  : > $T/calls
  PLAIN_PHONE_CHECK_CMD=$1 PLAIN_PHONE_GATE_MAX=20 zsh scripts/tf.sh phone > $T/out 2>&1
  rc=$?
}
posted() { grep -q "statuses/$(git rev-parse HEAD) -X POST -f state=$1 " $T/calls; }

phone 'print -r -- "$2 pass PHONECHECK motion=600" > $1/verdict'
check "a pass is put on the build's commit" '[[ $rc == 0 ]] && posted success && grep -q "build 2612010001 passed" $T/calls'
phone 'print -r -- "$2 fail 1 of 4 failed: A/b; Plain crashed on somebodys phone" > $1/verdict; exit 1'
check "a failure is put there, and ends with 1" '[[ $rc == 1 ]] && posted failure'
check "and its reason stays on this Mac" '! grep -q somebody $T/calls && grep -q somebody $T/out'
phone 'print -r -- "$2 away no phone" > $1/verdict; exit 3'
check "a phone away stays open, never a pass" '[[ $rc == 3 ]] && posted pending && ! posted success'
check "each build has its own status" 'grep -q "context=phone-check/2612010001 " $T/calls'
phone 'exit 7'
check "a check that dies without a word stays open too" '[[ $rc == 3 ]] && posted pending'
# On a test Mac the check goes on after its verdict: the rest still comes home once the worktree is gone.
phone 'print -r -- "$2 pass x" > $1/verdict; cd /; sleep 6; print ok > $1/restore'
check "a verdict that is home before the job ends is posted at once" '[[ $rc == 0 && ! -e $T/repo/build/tf-phone/2612010001/restore ]] && posted success'
check "and what comes after it still arrives" 'sleep 8; [[ $(<$T/repo/build/tf-phone/2612010001/restore) == ok ]]'
check "no worktree is left" '[[ $(git worktree list | wc -l) -eq 1 ]]'
zsh scripts/tf.sh status > $T/out 2>&1; rc=$?
check "status is green after a good run" '[[ $rc == 0 ]] && grep -q "build 2612010001 phone check: none" $T/out'
TF_LAST=failure zsh scripts/tf.sh status > $T/out 2>&1; rc=$?
check "and ends with 1 after a red one" '[[ $rc == 1 ]] && grep -q FAILED $T/out'
(( ! bad )) && print "tf-phone-test: ok"
exit $bad
