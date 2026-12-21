#!/bin/sh
# Makes the PLAIN_BLOCKED_WORDS value from a word-list file, without printing
# it (docs/messages-prod-deploy.md section 10).
#   usage: server/scripts/blocked-words-encode.sh <list.txt> <value file>
# The list: UTF-8, one entry a line, # comments. It must pass the loader and
# the lint of `plain-server words encode` (a refusal names a line number,
# never a word). The value is written to <value file> with mode 600 (it is
# replaced if it exists; its folder must exist). Only the entry count and the
# hash are printed: the same hash the server's start log and check-config
# print for that list.
set -eu

if [ $# -ne 2 ]; then
  echo "usage: $0 <list.txt> <value file>" >&2
  exit 2
fi
list=$1
out=$2
if [ ! -f "$list" ] || [ ! -r "$list" ]; then
  echo "blocked-words-encode: cannot read the list file" >&2
  exit 2
fi
dir=$(dirname "$out")
if [ ! -d "$dir" ]; then
  echo "blocked-words-encode: the value file's folder does not exist" >&2
  exit 2
fi
if [ -d "$out" ]; then
  echo "blocked-words-encode: the value file is a folder" >&2
  exit 2
fi
# The same file by any path (a symlink, a hard link): the list would be overwritten.
if [ -e "$out" ] && [ "$list" -ef "$out" ]; then
  echo "blocked-words-encode: the value file is the list file" >&2
  exit 2
fi

umask 077
tmp=$(mktemp "$dir/.blocked-words.XXXXXX")
errs=$(mktemp "${TMPDIR:-/tmp}/blocked-words-err.XXXXXX")
cleanup() { rm -f "$tmp" "$errs"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

server=$(cd "$(dirname "$0")/.." && pwd -P)
# The encoder's stdout (the value) goes only to the temp file; its stderr
# holds the count and hash, or a refusal that names a line number.
if ! (cd "$server" && go run ./cmd/plain-server words encode) < "$list" > "$tmp" 2> "$errs"; then
  cat "$errs" >&2
  echo "blocked-words-encode: refused; nothing written" >&2
  exit 1
fi
if [ ! -s "$tmp" ]; then
  echo "blocked-words-encode: the encoder wrote no value; nothing written" >&2
  exit 1
fi
chmod 600 "$tmp"
mv -f "$tmp" "$out"
grep '^words: ' "$errs" >&2 || true
echo "blocked-words-encode: value written (mode 600); set it with:" >&2
echo "  railway variable set PLAIN_BLOCKED_WORDS --stdin --skip-deploys -s plain-server -e production < <value file>" >&2
