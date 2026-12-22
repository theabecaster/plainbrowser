#!/bin/sh
# Starts plain-team under Litestream when a replica bucket is set: an empty
# volume is first restored from the bucket (the same device, queue position,
# reports and pending replies), then the bot runs as Litestream's child, so
# the WAL is shipped every second. The bot reads the replica's position from
# Litestream's local metrics and acknowledges rows, sends messages and
# answers "accepted" only behind it (team_replica.go).
set -eu

# run COMMAND...: runs it, passes the first SIGTERM or SIGINT on to it, and returns its own exit code.
signals=0 child="" passed=0
pass() {
  if [ -n "$child" ] && [ "$passed" -eq 0 ]; then
    passed=1
    kill -TERM "$child" 2>/dev/null || true
  fi
}
run() {
  trap 'signals=$((signals + 1)); pass' TERM INT
  "$@" &
  child=$!
  if [ "$signals" -gt 0 ]; then pass; fi
  result=0
  while :; do
    seen=$signals now=0
    wait "$child" || now=$?
    # 127: it had ended, and the wait before this one has its code.
    if [ "$now" -ne 127 ]; then result=$now; fi
    # A wait that a signal cut short says nothing of the child: wait again.
    if [ "$seen" -eq "$signals" ]; then return "$result"; fi
  done
}

# "bot" is how Litestream starts the bot: the bot's own exit code goes in a file, for the end below.
if [ "${1:-}" = bot ]; then
  code=0
  run /usr/local/bin/plain-team run || code=$?
  echo "$code" > "$PLAIN_TEAM_EXIT_FILE"
  exit "$code"
fi

DB="${PLAIN_TEAM_DB:-/data/plain-team.db}"
export PLAIN_TEAM_DB="$DB"
mkdir -p "$(dirname "$DB")"
if [ -n "${PLAIN_TEAM_BUCKET_NAME:-}" ]; then
  if [ ! -s "$DB" ]; then
    echo "plain-team: no state on the volume; restoring from the replica if it has one" >&2
    litestream restore -config /etc/litestream.yml -if-replica-exists "$DB"
  fi
  export PLAIN_TEAM_REPLICA_METRICS="http://127.0.0.1:9090/metrics"
  PLAIN_TEAM_EXIT_FILE="$(mktemp)"
  export PLAIN_TEAM_EXIT_FILE
  code=0
  run litestream replicate -config /etc/litestream.yml -exec "/usr/local/bin/plain-team-start bot" || code=$?
  # Litestream 0.3.13 can end 1 after a clean stop: when a checkpoint falls due in its final sync, it
  # takes its read lock again on a context it has already cancelled ("error closing db", "context
  # canceled"). It has copied and shipped the WAL by then, and the volume holds the state anyway. So
  # a stop that was asked for, whose bot ended 0, ends 0. Everything else keeps its code.
  if [ "$code" -eq 1 ] && [ "$signals" -gt 0 ] && [ "$(cat "$PLAIN_TEAM_EXIT_FILE")" = 0 ]; then
    echo "plain-team: stopped cleanly; litestream ended 1 after the bot's clean stop" >&2
    code=0
  fi
  exit "$code"
fi
echo "plain-team: PLAIN_TEAM_BUCKET_NAME is unset: the state lives on the volume only" >&2
exec /usr/local/bin/plain-team run
