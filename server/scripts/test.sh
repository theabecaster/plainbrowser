#!/bin/sh
# Runs the server's tests against a throwaway Postgres cluster: initdb in a
# temp dir, a random port, stopped and removed on exit. Never a shared or
# long-running database.
#   usage: scripts/test.sh [go test arguments]   (default: -race ./...)
# PG_BIN names the directory holding initdb, pg_ctl and postgres when they
# are not on PATH.
set -eu
cd "$(dirname "$0")/.."

find_pg() {
  if [ -n "${PG_BIN:-}" ]; then echo "$PG_BIN"; return; fi
  if command -v postgres >/dev/null 2>&1 && command -v initdb >/dev/null 2>&1; then
    dirname "$(command -v postgres)"; return
  fi
  for d in /opt/homebrew/opt/postgresql@17/bin /opt/homebrew/opt/postgresql@18/bin \
           /opt/homebrew/opt/postgresql@16/bin /usr/local/opt/postgresql@17/bin \
           /usr/lib/postgresql/17/bin /usr/lib/postgresql/16/bin; do
    if [ -x "$d/postgres" ]; then echo "$d"; return; fi
  done
  echo "test.sh: no Postgres found; set PG_BIN" >&2; exit 1
}
PG=$(find_pg)

DIR=$(mktemp -d "${TMPDIR:-/tmp}/plain-pg.XXXXXX")
cleanup() {
  "$PG/pg_ctl" -D "$DIR/data" -m immediate -w stop >/dev/null 2>&1 || true
  rm -rf "$DIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

"$PG/initdb" -D "$DIR/data" -U plain -A trust -E UTF8 --no-sync >/dev/null

# A free port: ask the kernel, then start at once. Retried on a lost race.
started=0
for try in 1 2 3 4 5; do
  PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  if "$PG/pg_ctl" -D "$DIR/data" -w -t 30 -l "$DIR/log" \
      -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c synchronous_commit=off -c full_page_writes=off -c max_connections=300 -c shared_buffers=128MB" \
      start >/dev/null 2>&1; then
    started=1; break
  fi
done
[ "$started" = 1 ] || { echo "test.sh: Postgres did not start" >&2; cat "$DIR/log" >&2 || true; exit 1; }

export PLAIN_TEST_DATABASE_URL="postgres://plain@127.0.0.1:$PORT/postgres?sslmode=disable"
export PLAIN_TEST_REQUIRE_DB=1
if [ $# -eq 0 ]; then set -- -race ./...; fi
go test "$@"
