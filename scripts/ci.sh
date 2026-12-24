#!/bin/zsh
# One job of the queue's `actions` host: runs a command on a GitHub-hosted Mac
# (.github/workflows/ci.yml, docs/testing.md "CI") and ends with the command's exit status. Only the
# queue calls it, once the job holds a slot, so nothing waits in line on GitHub:
#   ~/.claude/scripts/plain-remote.zsh actions <lane> '<command>'
#
# What goes up, in public: one commit with no parents and no person's name, of the tree this
# checkout had committed when the job was queued (uncommitted changes NOT included), pushed to ci/queue/<lane>, and the command. The
# command's output and exit status, build/test, build/check and build/*.log come back to
# build/actions/<lane>/ here.
# A passed run is deleted with its branch. A failed one is kept 2 days; the next job of any lane
# deletes it after that, and whatever a client that was killed outright left behind.
# Exit 75: nothing ran (GitHub started no Mac within 15 minutes, few API calls left, no answer).
set -uo pipefail
zmodload zsh/datetime
source "${0:A:h}/lib/common.zsh"
say() { print -u2 -r -- "ci: $*"; }
[[ -n ${PLAIN_ACTIONS_LOCKS:-} && -n ${PLAIN_ACTIONS_COMMIT:-} && -n ${PLAIN_LANE:-} && $# == 1 ]] || {
  say "the job queue runs this: ~/.claude/scripts/plain-remote.zsh actions <lane> '<command>'"; exit 2; }
cmd=$1 lane=$PLAIN_LANE head=$PLAIN_ACTIONS_COMMIT prefix=ci/queue/ keep_s=$(( 2 * 86400 ))
branch=$prefix$lane
unit=${PLAIN_ACTIONS_UNIT:-1}  # the queue's tests shorten a second
actions() { gh api "repos/{owner}/{repo}/actions/$1" "${@:2}"; }

# Nothing private goes up: no signing config or local settings in the commit, no name of this Mac, a
# test machine or a phone in the command or in what the lane adds (dev is public already).
files=$(git ls-tree --name-only $head scripts/local.env Config/Signing.local.xcconfig) || exit 2
[[ -z $files ]] || { say "the commit holds scripts/local.env or the signing config; nothing was sent"; exit 2; }
main=${$(git rev-parse --path-format=absolute --git-common-dir):h}
private=($HOME $(hostname -s) ${(f)"$(source $main/scripts/local.env >/dev/null 2>&1
  for h in ${${=PLAIN_BUILD_HOSTS:-}#*=} ${PLAIN_LINUX_HOST:-}; do print -l -- $h ${h#*@}; done
  print -l -- ${PLAIN_DEVICE:-} ${PLAIN_DUO_DEVICE:-})"})
public=$(git rev-parse -q --verify origin/dev) || public=$(git hash-object -t tree /dev/null)
added=$(git diff $public $head) || exit 2
if [[ -n $(print -r -- "+$cmd"$'\n'"$added" | grep '^+' | grep -wF -f <(print -l -- $private)) ]]; then
  say "the command or the lane's changes name this Mac, a test machine or a phone; nothing was sent"; exit 2
fi
[[ -z $(git status --porcelain) ]] || say "uncommitted changes are not included"

left=$(gh api rate_limit -q .resources.core.remaining) || { say "GitHub does not answer; nothing ran"; exit 75; }
(( left >= 1000 )) || { say "only $left GitHub API calls are left this hour (a job needs 1000 to start); nothing ran"; exit 75; }

# Deletes <branch> while it is still at <commit>.
drop_branch() { git push -q --force-with-lease="refs/heads/$1:$2" origin ":refs/heads/$1" 2>/dev/null; }
# A lane whose job runs now holds its lock (the queue's); this one's own job has pushed nothing yet.
running() { [[ $1 != $lane && -e $PLAIN_ACTIONS_LOCKS$1.lock ]] && ! /usr/bin/lockf -s -t 0 -k $PLAIN_ACTIONS_LOCKS$1.lock true; }
# What dead clients left: runs and branches of lanes with no job now, but for failures under 2 days.
sweep() {
  local runs refs id name sha state result made keep=()
  # The branches first: every one with a run then has it in the list.
  refs=$(git ls-remote origin "refs/heads/$prefix*") || return
  runs=$(actions "workflows/ci.yml/runs?event=workflow_dispatch&per_page=100" --paginate -q '.workflow_runs[]
    | select((.head_branch // "") | startswith("'$prefix'"))
    | "\(.id) \(.head_branch) \(.head_sha) \(.status) \(.conclusion) \(.created_at | fromdateiso8601)"') || return
  while read -r id name sha state result made; do
    [[ -n $id ]] || continue
    if running ${name#$prefix}; then keep+=($sha)
    elif [[ $state != completed ]]; then
      # Refused when the run has ended since: then its lane's client saw it end, and it stays.
      actions runs/$id/force-cancel -X POST >/dev/null 2>&1 || keep+=($sha)
    elif [[ $result == (success|cancelled) ]] || (( EPOCHSECONDS - made > keep_s )); then actions runs/$id -X DELETE >/dev/null 2>&1
    else keep+=($sha); fi
  done <<<$runs
  while read -r sha name; do
    name=${name#refs/heads/}
    [[ -z $sha ]] || (( ${keep[(Ie)$sha]} )) || running ${name#$prefix} || drop_branch $name $sha
  done <<<$refs
}
sweep

run="" commit="" pushed=0 asked=0 napper=""
# The run of this job's commit, when GitHub's answer to the start was lost.
find_run() { actions "runs?branch=$branch&head_sha=$commit" -q '.workflow_runs[0].id // empty' 2>/dev/null; }
# Stops the run and takes it off GitHub. The queue's watchdog gives a stopped job 30 s: a run is
# deleted only once it has ended, so one try after 15 s; the next job's sweep gets what is left.
take_back() {
  (( pushed )) || return 0
  [[ -n $run ]] || (( ! asked )) || run=$(find_run)
  [[ -n $run ]] && actions runs/$run/force-cancel -X POST >/dev/null 2>&1
  drop_branch $branch $commit
  [[ -n $run ]] && { sleep $(( 15 * unit )); actions runs/$run -X DELETE >/dev/null 2>&1; }
}
stopped() { trap '' HUP INT TERM PIPE; [[ -n $napper ]] && kill $napper 2>/dev/null; take_back; exit $1; }
trap 'stopped 129' HUP; trap 'stopped 130' INT; trap 'stopped 143' TERM
nap() { sleep $(( $1 * unit )) & napper=$!; wait $napper; napper=""; }

commit=$(TZ=UTC GIT_AUTHOR_NAME="Plain CI" GIT_AUTHOR_EMAIL=ci@plain.invalid GIT_COMMITTER_NAME="Plain CI" \
  GIT_COMMITTER_EMAIL=ci@plain.invalid git commit-tree "$head^{tree}" -m "ci: $lane") || exit 1
pushed=1
git push -q -f origin "${commit}:refs/heads/${branch}" 2>/dev/null || { say "could not push $branch; nothing ran"; exit 75; }
asked=1 began=$EPOCHSECONDS
run=$(actions workflows/ci.yml/dispatches -X POST -f ref=$branch -f "inputs[command]=$cmd" \
  -F return_run_details=true -q .workflow_run_id)
if [[ $run != <-> ]]; then
  # No, or an answer that was lost: only GitHub's own list says that nothing runs.
  run=""; nap 20
  run=$(find_run) || { say "GitHub did not say whether the job started; it may have run"; take_back; exit 1; }
  [[ -n $run ]] || { say "GitHub did not start the job; nothing ran"; take_back; exit 75; }
fi
url=https://github.com/$(git remote get-url origin | sed -E 's#^.*github\.com[:/]##; s#\.git$##')/actions/runs/$run
say "$(git rev-parse --short $head) is on GitHub: $url"

# One status call a round: every 20 s until a Mac starts, then every 30 s, every minute after
# 10 minutes, and up to 4 minutes apart while GitHub gives no answer.
job="" state="" step="" shown="" errors=0 start=0
while [[ $state != completed ]]; do
  if (( errors )); then nap $(( errors > 3 ? 240 : 30 << (errors - 1) ))
  elif (( ! start )); then nap 20
  else nap $(( EPOCHSECONDS - start < 600 ? 30 : 60 )); fi
  if ! job=$(actions "runs/$run/jobs" -q '.jobs[0] // {status: "queued"}'); then
    (( ++errors < 12 )) && continue
    say "GitHub has not answered for half an hour; stopping the run"; take_back; exit 1
  fi
  errors=0 state=$(jq -r .status <<<$job)
  step=$(jq -r '[.steps[]? | select(.status == "in_progress").name][0] // empty' <<<$job)
  if [[ $state == (in_progress|completed) ]]; then (( start )) || start=$EPOCHSECONDS
  elif (( EPOCHSECONDS - began >= 900 * unit )); then
    say "GitHub started no Mac within 15 minutes; nothing ran, use a test Mac"; take_back; exit 75
  fi
  [[ -n $step && $step != $shown ]] && { say "$step"; shown=$step; }
done

out=build/actions/$lane
rm -rf $out; mkdir -p $out
gh run download $run -n results -D $out >/dev/null 2>&1
rc=$(cat $out/exit 2>/dev/null)
[[ -f $out/output.log ]] && cat $out/output.log
result=$(jq -r .conclusion <<<$job)
jq -r 'def t: sub("\\.[0-9]+"; "") | fromdateiso8601;
  def s($n): [.steps[]? | select(.name == $n and .completed_at != null and .started_at != null)][0] | if . then (.completed_at | t) - (.started_at | t) else 0 end;
  "ci: waited for a Mac \((.started_at | t) - (.created_at | t))s, set up \(((.completed_at | t) - (.started_at | t)) - s("Command") - s("Results"))s, command \(s("Command"))s, results \(s("Results"))s"' <<<$job >&2 2>/dev/null
[[ -f $out/output.log ]] && say "results in $out"
# The lane's builds of its earlier jobs: the newest is the one its next job starts from.
for id in $(actions "caches?ref=refs/heads/$branch&sort=created_at&direction=desc" -q '.actions_caches[1:][].id' 2>/dev/null); do
  actions caches/$id -X DELETE >/dev/null 2>&1
done
if [[ $result == success && $rc == 0 ]]; then
  drop_branch $branch $commit
  actions runs/$run -X DELETE >/dev/null 2>&1 || say "could not delete the run; the next job does"
  exit 0
fi
if [[ $rc != <1-> ]]; then
  # No result of the command: the Mac failed before it (nothing ran), or was lost or stopped in it.
  if [[ $(jq -r '[.steps[]? | select(.name == "Command").conclusion][0]' <<<$job) == skipped ]]; then
    say "the hosted Mac failed before the command; nothing ran"; rc=75
  else say "the run ended ($result) with no result of the command"; rc=1; fi
  gh api --allow-escape-sequences "repos/{owner}/{repo}/actions/jobs/$(jq -r .id <<<$job)/logs" 2>/dev/null | tr -d '\033' | tail -40
fi
say "kept 2 days: $url"
exit $rc
