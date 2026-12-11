#!/bin/zsh
# Says whether the cookie banner rules Plain ships are current. DuckDuckGo publishes autoconsent
# rule fixes almost daily, so a release should carry a recent one (docs/workflow.md, Land).
#
# Usage: tools/autoconsent/check.sh [--latest VERSION] [--strict]
#   --latest VERSION  compare with VERSION instead of asking npm (no network: dry runs, tests)
#   --strict          exit 1 when the bundled rules are behind (default: warn and exit 0)
#
# Compares three versions: the one built into the app (the banner of
# Packages/PlainKit/Sources/ContentBlocking/Resources/CookieBanners/autoconsent.js), the pin in
# tools/autoconsent/package.json, and npm's latest @duckduckgo/autoconsent. Prints one line;
# a line starting with "warning:" says what to do. Never changes anything.
set -uo pipefail
here=${0:A:h}
root=${here:h:h}
bundle=$root/Packages/PlainKit/Sources/ContentBlocking/Resources/CookieBanners/autoconsent.js
latest="" strict=0
while (( $# )); do
  case $1 in
    --latest) (( $# >= 2 )) || { print -u2 "usage: $0 [--latest VERSION] [--strict]"; exit 2; }; latest=$2; shift 2 ;;
    --strict) strict=1; shift ;;
    *) print -u2 "usage: $0 [--latest VERSION] [--strict]"; exit 2 ;;
  esac
done

semver='[0-9]+\.[0-9]+\.[0-9]+'
bundled=$(head -c 400 "$bundle" 2>/dev/null | grep -Eo "autoconsent $semver" | head -1 | cut -d' ' -f2)
pinned=$(grep -Eo "\"@duckduckgo/autoconsent\": *\"$semver\"" "$here/package.json" | grep -Eo "$semver")
if [[ -z $bundled ]]; then
  print "warning: autoconsent: no version in $bundle; rebuild it (cd tools/autoconsent && npm ci && npm run build)"
  exit $strict
fi
if [[ -n $pinned && $pinned != $bundled ]]; then
  print "warning: autoconsent: package.json pins $pinned but the app has $bundled; rebuild (cd tools/autoconsent && npm ci && npm run build)"
  exit $strict
fi
if [[ -z $latest ]]; then
  latest=$(curl -fsS --max-time 10 https://registry.npmjs.org/@duckduckgo%2fautoconsent/latest 2>/dev/null \
    | grep -Eo "\"version\": *\"$semver\"" | head -1 | grep -Eo "$semver")
  if [[ -z $latest ]]; then
    print "autoconsent: $bundled bundled; npm could not be reached to compare"
    exit 0
  fi
fi
[[ $latest =~ "^$semver\$" ]] || { print -u2 "autoconsent: '$latest' is not a version"; exit 2; }

# Succeeds when $1 is older than $2 (numeric, part by part).
older() {
  local -a a b; a=(${(s:.:)1}); b=(${(s:.:)2})
  local i
  for i in 1 2 3; do
    (( a[i] < b[i] )) && return 0
    (( a[i] > b[i] )) && return 1
  done
  return 1
}
if older $bundled $latest; then
  print "warning: autoconsent: the app has $bundled, npm has $latest; bump the pin in tools/autoconsent/package.json, run npm ci && npm run build there, run CookieBannerTests, and land it before the release"
  exit $strict
fi
print "autoconsent: $bundled, current"
exit 0
