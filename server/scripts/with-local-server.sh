#!/bin/sh
# Runs a command against a local server: a throwaway Postgres (as scripts/test.sh) and the Go
# server in the dev environment with dev sign-in on, both stopped and removed on exit.
#   usage: scripts/with-local-server.sh <command...>
# The command gets PLAIN_MESSAGES_TEST_URL and PLAIN_DEV_AUTH_SECRET (a fresh random value per run,
# never the dev server's). The test friends exist (plain-server testers), and so do the App Review
# accounts when PLAIN_REVIEW_EMAIL is set (plain-server review setup). The app's engine tests use it:
#   scripts/with-local-server.sh sh -c 'cd ../Packages/PlainKit && swift test --filter MessagesTests'
# APORT picks the port (default 18080); PG_BIN the Postgres binaries.
set -u
SERVER=$(cd "$(dirname "$0")/.." && pwd)
PG=${PG_BIN:-}
if [ -z "$PG" ]; then
  for d in /opt/homebrew/opt/postgresql@17/bin /opt/homebrew/opt/postgresql@18/bin /opt/homebrew/opt/postgresql@16/bin \
           /usr/local/opt/postgresql@17/bin /usr/lib/postgresql/17/bin /usr/lib/postgresql/16/bin; do
    if [ -x "$d/postgres" ]; then PG=$d; break; fi
  done
fi
[ -n "$PG" ] || { echo "with-local-server.sh: no Postgres found; set PG_BIN" >&2; exit 1; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/plain-msgcore.XXXXXX")
cleanup() {
  [ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null
  "$PG/pg_ctl" -D "$DIR/data" -m immediate -w stop >/dev/null 2>&1 || true
  rm -rf "$DIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
"$PG/initdb" -D "$DIR/data" -U plain -A trust -E UTF8 --no-sync >/dev/null
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
"$PG/pg_ctl" -D "$DIR/data" -w -t 30 -l "$DIR/log" -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null || exit 1
"$PG/createdb" -h 127.0.0.1 -p "$PORT" -U plain plain
SECRET=$(openssl rand -hex 24)
KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
(cd "$SERVER" && go build -o "$DIR/plain-server" ./cmd/plain-server) || exit 1
APORT=${APORT:-18080}
# One environment for the server and its commands (testers, review setup). srv replaces the shell
# it runs in: call it in the background or in a subshell.
srv() {
  exec env PLAIN_ENV=dev PLAIN_ADDR="127.0.0.1:$APORT" DATABASE_URL="postgres://plain@127.0.0.1:$PORT/plain?sslmode=disable" \
    PLAIN_RATE_KEY="$KEY" PLAIN_TOMBSTONE_KEY="$KEY" PLAIN_HOST_ROUTING=0 PLAIN_DEV_AUTH_SECRET="$SECRET" \
    PLAIN_LOG_LEVEL="${LOG:-warn}" "$DIR/plain-server" "$@"
}
srv > "${SERVER_LOG:-$DIR/server.log}" 2>&1 &
SPID=$!
for i in $(seq 50); do curl -sf -o /dev/null "http://127.0.0.1:$APORT/readyz" && break; sleep 0.2; done
# The friends the bot's TestE2E signs in as; with PLAIN_REVIEW_EMAIL and the other review variables
# set, also the App Review accounts TestReviewE2E uses.
(srv testers --invites 0) >/dev/null || exit 1
if [ -n "${PLAIN_REVIEW_EMAIL:-}" ]; then (srv review setup) >/dev/null || exit 1; fi
PLAIN_MESSAGES_TEST_URL=http://127.0.0.1:$APORT PLAIN_DEV_AUTH_SECRET=$SECRET "$@"
