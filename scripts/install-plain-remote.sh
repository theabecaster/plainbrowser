#!/bin/zsh
# Installs the shared job queue, scripts/lib/plain-remote.zsh, as ~/.claude/scripts/plain-remote.zsh
# (the path every session calls). Atomic: the new file is written next to the old one and renamed
# over it, so a job that is starting never reads half a file and running jobs keep the copy they
# started with. Checks the syntax first. Prints the old file's backup path when it replaced one.
# Usage: scripts/install-plain-remote.sh [--check]   (--check: only say whether it differs)
set -euo pipefail
src=${0:A:h}/lib/plain-remote.zsh
dest=$HOME/.claude/scripts/plain-remote.zsh
zsh -n $src
if [[ -f $dest ]] && cmp -s $src $dest; then echo "plain-remote: up to date ($dest)"; exit 0; fi
if [[ ${1:-} == --check ]]; then echo "plain-remote: $dest differs from $src"; exit 1; fi
mkdir -p ${dest:h}
tmp=$(mktemp ${dest:h}/.plain-remote.XXXXXX)
trap 'rm -f $tmp' EXIT
cp $src $tmp
chmod 755 $tmp
if [[ -f $dest ]]; then
  backup=$(mktemp ${TMPDIR:-/tmp}/plain-remote.backup.XXXXXX)
  cp -p $dest $backup
  echo "plain-remote: previous copy saved as $backup"
fi
mv -f $tmp $dest
trap - EXIT
echo "plain-remote: installed $dest"
