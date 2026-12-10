#!/bin/zsh
# Plain Team's help: compiles docs/help/*.md into the app's bundle, and gates what ships
# (docs/research/team-friend-design.md §5.2, §18).
#
#   scripts/help-build.sh              compile the dev bundle (build 0: every article) into
#                                      Packages/PlainKit/Sources/FeatureUI/Resources/help.json, and
#                                      the bot's copy of it, tools/plain-friends/help/help-dev.json
#                                      (the dev server answers Plain Dev builds from it);
#                                      commit it with the articles
#   scripts/help-build.sh --check      fail when the committed bundle is stale (check.sh --lint)
#   scripts/help-build.sh --build <n>  the app's bundle for build n, and the bot's copy of exactly
#                                      those bytes, tools/plain-friends/help/help-<n>.json
#                                      (testflight.sh, local archive). n on the yyMMddHHmm scale of
#                                      `since`: stamped, articles whose `since` is above n left out.
#                                      Any other n (a hand-picked small number): the dev bundle, as
#                                      Xcode Cloud ships it, refused if an article is not out yet
#   scripts/help-build.sh --bot <n>    the bot's copy for build n: the committed bundle, byte for byte,
#                                      which is what an Xcode Cloud archive of this commit holds
#   scripts/help-build.sh --diff       print the help changed since the last TestFlight build
#   scripts/help-build.sh --approve    record that the lead read that diff (this help, exactly)
#   scripts/help-build.sh --gate [--cloud]
#                                      exit 0 when the help may ship: the bundle is fresh, and the
#                                      help is unchanged since the last TestFlight build or approved
#                                      (else exit 1). --cloud: exit 3 when an article or change has
#                                      a `since` still in the future, which only a stamped local
#                                      build can leave out (Xcode Cloud ships the dev bundle)
#
# The last TestFlight build is the highest tf/<build> tag. Approvals are kept in the repository's
# shared git folder (plain-help-approved.log), one line per approved help: date, digest, base tag.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

py=(python3 -I scripts/lib/help_build.py)
die() { print -u2 "help-build.sh: $*"; exit 1; }
last_tf() {
  git tag -l 'tf/*' | sed -n 's|^tf/\([0-9][0-9]*\)$|\1|p' | sort -n | tail -1
}
approvals=${PLAIN_HELP_APPROVALS:-$(git rev-parse --git-common-dir)/plain-help-approved.log}  # env: tests
approvals=${approvals:A}
# The help's sources: the articles, the phrase lists and lines, and the place catalog.
sources=(docs/help Packages/PlainKit/Sources/BrowserCore/HelpPlace.swift)

bundle=Packages/PlainKit/Sources/FeatureUI/Resources/help.json
bot_copy() { mkdir -p tools/plain-friends/help; cp $bundle tools/plain-friends/help/help-$1.json; }
# A build number on the scale of `since` (yyMMddHHmm, ten digits): only those are compared.
on_scale() { [[ $1 =~ '^[0-9]{10}$' ]]; }
future_now() { $py future $(date +%y%m%d%H%M); }

changed_since() {  # 0 when the help differs from tf/$1 (or there is no tag)
  [[ -n $1 ]] || return 0
  ! git diff --quiet "tf/$1" -- $sources 2>/dev/null || [[ -n $(git ls-files --others --exclude-standard -- $sources) ]]
}

case ${1:-} in
  "")
    $py compile 0
    bot_copy dev
    print "help: wrote Packages/PlainKit/Sources/FeatureUI/Resources/help.json (dev, every article) and tools/plain-friends/help/help-dev.json" ;;
  --check)
    $py check
    cmp -s $bundle tools/plain-friends/help/help-dev.json \
      || die "tools/plain-friends/help/help-dev.json is not the committed bundle: run scripts/help-build.sh" ;;
  --build)
    [[ ${2:-} =~ '^[0-9]+$' ]] || die "--build needs a build number"
    if on_scale $2; then
      $py compile $2
    else
      future=$(future_now)
      [[ -z $future ]] || die "build $2 is not a yyMMddHHmm number, so these articles cannot be left out: ${(f)future}"
      $py check || die "the committed bundle is stale (scripts/help-build.sh)"
    fi
    bot_copy $2
    print "help: build $2's bundle; the bot's copy (the same bytes) is tools/plain-friends/help/help-$2.json" ;;
  --bot)
    [[ ${2:-} =~ '^[0-9]+$' ]] || die "--bot needs a build number"
    $py check || die "the committed bundle is stale (scripts/help-build.sh)"
    bot_copy $2
    print "help: the bot's copy (the committed bundle) is tools/plain-friends/help/help-$2.json" ;;
  --diff)
    tf=$(last_tf)
    if [[ -z $tf ]]; then
      print "help: no TestFlight tag; all of docs/help is new"
      git ls-files -- docs/help
    elif ! changed_since $tf; then
      print "help: unchanged since TestFlight build $tf"
    else
      print "help: changed since TestFlight build $tf (tf/$tf):"
      git diff --stat "tf/$tf" -- $sources
      git ls-files --others --exclude-standard -- $sources | sed 's/^/  new, not committed: /'
      git diff "tf/$tf" -- $sources
    fi ;;
  --approve)
    $py check || die "compile and commit the bundle first (scripts/help-build.sh)"
    d=$($py digest) tf=$(last_tf)
    print -r -- "$(date +%Y-%m-%dT%H:%M) $d tf/${tf:-none}" >> $approvals
    print "help: approved this help (${d:0:12}), against tf/${tf:-none}" ;;
  --gate)
    $py check || exit 1
    tf=$(last_tf)
    if ! changed_since "$tf"; then
      print "help: unchanged since TestFlight build $tf"
    else
      d=$($py digest)
      if [[ -f $approvals ]] && awk -v d=$d '$2 == d { found = 1 } END { exit !found }' $approvals; then
        print "help: approved (${d:0:12})"
      else
        print -u2 "help-build.sh: the help changed since TestFlight build ${tf:-(none)} and nobody approved it."
        print -u2 "  Read it: scripts/help-build.sh --diff; then record it: scripts/help-build.sh --approve"
        exit 1
      fi
    fi
    if [[ ${2:-} == --cloud ]]; then
      future=$(future_now)
      if [[ -n $future ]]; then
        print -u2 "help-build.sh: Xcode Cloud ships every article unstamped, and these are not out yet: ${(f)future}"
        exit 3
      fi
    fi ;;
  -h|--help) sed -n '2,30p' $0 ;;
  *) die "unknown argument $1 (see --help)" ;;
esac
