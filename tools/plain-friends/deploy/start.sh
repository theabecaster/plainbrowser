#!/bin/sh
# Starts plain-team under Litestream when a replica bucket is set: an empty
# volume is first restored from the bucket (the same device, queue position,
# reports and pending replies), then the bot runs as Litestream's child, so
# the WAL is shipped every second. The bot reads the replica's position from
# Litestream's local metrics and acknowledges rows, sends messages and
# answers "accepted" only behind it (team_replica.go).
set -eu
DB="${PLAIN_TEAM_DB:-/data/plain-team.db}"
export PLAIN_TEAM_DB="$DB"
mkdir -p "$(dirname "$DB")"
if [ -n "${PLAIN_TEAM_BUCKET_NAME:-}" ]; then
  if [ ! -s "$DB" ]; then
    echo "plain-team: no state on the volume; restoring from the replica if it has one" >&2
    litestream restore -config /etc/litestream.yml -if-replica-exists "$DB"
  fi
  export PLAIN_TEAM_REPLICA_METRICS="http://127.0.0.1:9090/metrics"
  exec litestream replicate -config /etc/litestream.yml -exec "/usr/local/bin/plain-team run"
fi
echo "plain-team: PLAIN_TEAM_BUCKET_NAME is unset: the state lives on the volume only" >&2
exec /usr/local/bin/plain-team run
