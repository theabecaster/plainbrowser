#!/bin/zsh
# Tests of scripts/tf-secrets-setup.sh and scripts/tf-key.sh with a stand-in gh, a stand-in Apple and
# made-up values: no network, no real key, nothing on GitHub. Also reads the workflow for what must never
# be in it. scripts/check.sh --lint runs it.
set -uo pipefail
root=${0:A:h:h:h}
T=$(mktemp -d -t tf-secrets-test) || exit 2
trap 'rm -rf -- "$T"' EXIT
bad=0
check() { if eval "$2"; then print "  ok   $1"; else print "  FAIL $1"; bad=1; fi; }

ISSUER=01234567-89ab-cdef-0123-456789abcdef KEYID=TESTKEY123 BODY=NotARealKeyJustAWordToLookFor
mkdir $T/bin $T/set $T/home
print -l -- "-----BEGIN PRIVATE KEY-----" $BODY "-----END PRIVATE KEY-----" > "$T/AuthKey_$KEYID.p8"
# gh: logs its arguments, keeps what a secret's stdin held, and answers for the environments.
cat > $T/bin/gh <<'EOF'
#!/bin/zsh
print -r -- "$*" >> $T/args
case "$*" in
  "auth status"*) exit 0 ;;
  "repo view"*) print o/r ;;
  "secret set"*) [[ ! -t 0 ]] || exit 1; cat > "$T/set/$5.$3" ;;
  "secret list"*) for f in $T/set/$4.*(N); do print ${f:e}; done ;;
  "api repos/o/r/environments/testflight/deployment-branch-policies") print -r -- "{\"branch_policies\":[{\"name\":\"${TF_BRANCH:-dev}\",\"type\":\"branch\"}]}" ;;
  "api repos/o/r/environments/app-store/deployment-branch-policies") print -r -- '{"branch_policies":[{"name":"release/*","type":"branch"}]}' ;;
  "api repos/o/r/environments/app-store") [[ -z ${TF_NO_STORE:-} ]] || { print -u2 "gh: Not Found (HTTP 404)"; exit 1; }
    print -r -- '{"deployment_branch_policy":{"custom_branch_policies":true},"protection_rules":[{"type":"required_reviewers","reviewers":[{}]}]}' ;;
  "api repos/o/r/environments/testflight") print -r -- '{"deployment_branch_policy":{"custom_branch_policies":true},"protection_rules":[]}' ;;
  *) print -u2 "unexpected: $*"; exit 1 ;;
esac
EOF
# node: Apple's answer, and only when the key file is the owner's own.
cat > $T/bin/node <<'EOF'
#!/bin/zsh
print -r -- "$*" >> $T/args
[[ $ASC_KEY == $T/AuthKey_*.p8 && -n $ASC_KEY_ID && -n $ASC_ISS ]] || exit 1
print -r -- ${TF_APPLE:-200}
EOF
chmod +x $T/bin/gh $T/bin/node
export T
setup() {  # setup <name> <typed text> [VAR=value...]
  : > $T/args
  print -rn -- "$2" | env -i PATH=$T/bin:/usr/bin:/bin:/usr/sbin:/sbin HOME=$T/home T=$T TF_SETUP_NO_OPEN=1 "${@:3}" \
    zsh $root/scripts/tf-secrets-setup.sh > $T/$1.out 2>&1
  print $? > $T/$1.rc
}
nothing_set() { [[ -z $(print -rl -- $T/set/*(N)) ]]; }
leaks() { grep -qE "$BODY|$ISSUER" "$@"; }

setup closed "$T/AuthKey_$KEYID.p8"$'\n'"$ISSUER"$'\n' TF_BRANCH='*'
check "stops when an environment is open to other branches" '[[ $(<$T/closed.rc) != 0 ]] && nothing_set && grep -q "not ready" $T/closed.out'
check "and asks for nothing first" '! grep -q "Drag the" $T/closed.out'
setup missing "$T/AuthKey_$KEYID.p8"$'\n'"$ISSUER"$'\n' TF_NO_STORE=1
check "stops when an environment is missing" '[[ $(<$T/missing.rc) != 0 ]] && nothing_set'
setup refused "$T/AuthKey_$KEYID.p8"$'\n'"$ISSUER"$'\n' TF_APPLE=403
check "stops when the key is not an Admin key" '[[ $(<$T/refused.rc) != 0 ]] && nothing_set && grep -q "not an Admin key" $T/refused.out'
setup wrong "$T/bin/gh"$'\n'"$ISSUER"$'\n'
check "stops when the file is no key" '[[ $(<$T/wrong.rc) != 0 ]] && nothing_set'

setup good "$T/AuthKey_$KEYID.p8 "$'\n'"$ISSUER"$'\n'
check "sets all three secrets in both environments" '[[ $(<$T/good.rc) == 0 && $(print -l $T/set/*(N) | wc -l) -eq 6 ]]'
for e in testflight app-store; do
  check "$e: the values arrive exact" 'cmp -s $T/set/$e.ASC_KEY_P8 $T/AuthKey_$KEYID.p8 && [[ $(<$T/set/$e.ASC_KEY_ID) == $KEYID && $(<$T/set/$e.ASC_ISSUER_ID) == $ISSUER ]]'
done
check "no value is on a command line or on the screen" '! leaks $T/args $T/good.out && ! grep -q $KEYID $T/args'
check "names are listed at the end" 'grep -q "app-store holds: .*ASC_KEY_P8" $T/good.out'
check "nothing is left in the home folder" '[[ -z $(print -rl -- $T/home/*(DN)) ]]'

# scripts/tf-key.sh: the key is a private file while the command runs, and gone after it.
key() { env -i PATH=/usr/bin:/bin RUNNER_TEMP=$T ASC_KEY_P8="$(<$T/AuthKey_$KEYID.p8)" ASC_KEY_ID=$KEYID ASC_ISSUER_ID=$ISSUER "$@"; }
key $root/scripts/tf-key.sh sh -c 'ls -l "$ASC_KEY" | cut -c1-10; grep -c BEGIN "$ASC_KEY"; echo "in the environment: [${ASC_KEY_P8:-}]"; exit 7' > $T/key.out 2>&1
rc=$?
check "the key's file is private, whole, and not in the environment" '[[ $rc == 7 && $(<$T/key.out) == $'"'"'-rw-------\n1\nin the environment: []'"'"' ]]'
check "and gone afterwards, also after a failure" '[[ ! -e $T/asc-key.p8 ]]'
key ASC_KEY_P8= $root/scripts/tf-key.sh true > $T/none.out 2>&1; rc=$?
check "a missing secret is a failure, never green" '[[ $rc != 0 ]] && grep -q "::error::The secret ASC_KEY_P8 is missing" $T/none.out'

# The workflow: what would open the secrets to strangers is not in it.
flow=$root/.github/workflows/testflight.yml
code=$(sed 's/#.*//' $flow)
check "no pull request, workflow_run or cache in the workflow" '! grep -qE "pull_request|workflow_run:|actions/cache|repository_dispatch" <<<$code'
check "every action is pinned to a full commit" '[[ -z $(grep -E "^ *(- )?uses:" $flow | grep -vE "uses: actions/checkout@[0-9a-f]{40} # v") ]]'
check "every build gets a plan of its own attempt" 'grep -q "PLANNED\" = \"\$GITHUB_RUN_ATTEMPT" $flow'
check "no input reaches a script" '! grep -qE "inputs\.|github\.event\." <<<$code'
check "the job that can write has no secret, and the jobs with secrets cannot write" 'awk "/^  [a-z]+:\$/ { job = \$1 } /contents: write/ { w[job] = 1 } /secrets\\./ { s[job] = 1 } END { for (j in w) if (j in s) exit 1; exit !(length(w) == 1) }" $flow'
check "no other workflow names a secret or these environments" '! grep -lE "secrets\.|environment:" $root/.github/workflows/*.yml(N) | grep -qv "/testflight.yml\$"'
(( ! bad )) && print "tf-secrets-test: ok"
exit $bad
