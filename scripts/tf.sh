#!/bin/zsh
# The lead's side of the TestFlight pipeline (docs/development.md, "TestFlight"). Holds no secret.
#
#   scripts/tf.sh before [rev]            what a push of rev (default HEAD) to dev would do: ship or not,
#                                         and whether the server must be promoted first. Exit 3: held
#   scripts/tf.sh status                  the pipeline's last runs and the newest builds' phone checks.
#                                         Exit 1 when the newest finished run failed
#   scripts/tf.sh phone [build]           the phone check of the newest build (or that one) on the test
#                                         iPhone, through the queue; its result goes on the commit
#   scripts/tf.sh record <build> [commit] finish the record of an uploaded build: tag, note, bot's help
set -euo pipefail
source "${0:A:h}/lib/common.zsh"
rules=(python3 -I scripts/lib/tf_rules.py)
die() { print -u2 -r -- "tf.sh: $*"; exit 1; }
usage() { sed -n '4,12s/^#//p' ${0:A}; exit 2; }
api() { gh api "repos/{owner}/{repo}/$1" "${@:2}"; }
newest() { git tag -l 'tf/*' | sed -nE 's|^tf/([1-9][0-9]{9})$|\1|p' | sort -n | tail -${1:-1}; }
fresh() { git fetch -q --tags origin +refs/heads/dev:refs/remotes/origin/dev || die "could not fetch from GitHub"; }
phone_state() { api "commits/$1/status" -q '[.statuses[] | select(.context == "phone-check/'$2'")][0] | if . then .state + ": " + (.description // "") else "none" end'; }

case ${1:-} in
  before)
    fresh
    rev=${2:-HEAD}
    same=$($rules last $rev)
    if [[ -n $same ]]; then print "ships nothing: the app is the same as in build $same"; exit 0; fi
    print "ships: the app differs from the last build"
    print "help: merging is the approval of its text; read it first: scripts/help-build.sh --diff"
    $rules server $rev ;;
  status)
    fresh
    api actions/workflows/testflight.yml --silent 2>/dev/null || die "GitHub does not know the pipeline: its workflow never ran (or GitHub does not answer)"
    api "actions/workflows/testflight.yml/runs?per_page=6" \
      -q '.workflow_runs[] | [.created_at, (.conclusion // .status), .head_branch, .head_sha[0:9], .html_url] | @tsv'
    for b in ${(f)"$(newest 3)"}; do print "build $b phone check: $(phone_state $(git rev-parse "tf/$b^{commit}") $b)"; done
    print "after a build: pull dev, then promote server-prod so the bot has the build's help (docs/messages-prod-deploy.md, 'After every TestFlight build')"
    last=$(api "actions/workflows/testflight.yml/runs?per_page=10&status=completed" -q '[.workflow_runs[] | select(.conclusion != "cancelled")][0].conclusion // "none"')
    [[ $last != (failure|timed_out|startup_failure) ]] || die "the newest finished run FAILED" ;;
  phone)
    fresh
    build=${2:-$(newest)}
    [[ $build == <-> ]] || die "no build"
    sha=$(git rev-parse -q --verify "refs/tags/tf/$build^{commit}") || die "no tag tf/$build"
    main=${$(git rev-parse --path-format=absolute --git-common-dir):h}
    tree=$main/.claude/worktrees/tf-phone-$build out=$main/build/tf-phone/$build
    [[ ! -e $tree ]] || die "$tree is there already: another check of this build runs, or one was killed"
    post() { api "statuses/$sha" -X POST -f state=$1 -f context=phone-check/$build -f "description=${2[1,130]}" >/dev/null || { print -u2 "tf.sh: could not post the result on GitHub"; post_failed=1; }; }
    source "$ROOT/scripts/lib/phone-gate.zsh"
    # A build that is still ending can write into the folder while git removes it, or make it again
    # just after: once more, then.
    done_with() { phone_gate_stop || true; git -C $main worktree remove --force $tree || true; sleep 3; rm -rf -- $main/.claude/worktrees/tf-phone-$build; git -C $main worktree prune; }
    git worktree add -q --detach $tree $sha
    trap done_with EXIT; trap 'exit 130' INT TERM HUP
    for f in scripts/local.env Config/Signing.local.xcconfig; do [[ ! -f $main/$f ]] || cp $main/$f $tree/$f; done
    cd $tree
    if [[ -z ${PLAIN_PHONE_CHECK_CMD:-} ]]; then xcodegen generate --quiet; fi
    # Nothing waits for this one, so the phone and its line get half an hour.
    PLAIN_PHONE_GATE_MAX=${PLAIN_PHONE_GATE_MAX:-1800}
    phone_gate_start $out tf-phone-$build
    post_failed=0 rc=0; phone_gate_wait || rc=$?
    v=$(phone_gate_verdict) || v=""
    # Public: the outcome only, never what the phone or this Mac said.
    if (( rc )); then post failure "build $build failed the phone check"; die "$(phone_gate_words)"
    elif [[ $v == pass* ]]; then post success "build $build passed on the test iPhone"
    else post pending "build $build is not checked yet: the phone was away"; exit 3; fi
    (( ! post_failed )) || die "the phone check passed, but GitHub still shows it as open" ;;
  record)
    [[ ${2:-} == <-> ]] || usage
    fresh
    # Without the commit: the one this checkout is at, which must be on dev or a release branch.
    sha=$(git rev-parse --verify "${3:-HEAD}^{commit}")
    [[ -n $(git branch -r --contains $sha --list 'origin/dev' 'origin/release/*') ]] || die "that commit is on neither dev nor a release branch"
    python3 -I scripts/lib/tf_record.py $2 $sha ;;
  *) usage ;;
esac
