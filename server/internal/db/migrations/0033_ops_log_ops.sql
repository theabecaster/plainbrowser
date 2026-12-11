-- The moderation write commands' machine-readable mode (docs/moderation-cli.md,
-- "Writes with --json"): a caller names each write with an op token, the write
-- records it on its own log row in its own transaction, and `log --op` says
-- later whether it happened. `ops cancel` records a token no write may use.
-- Additive only: the previous build's inserts name neither column, so its rows
-- during the deploy overlap get no token and count as changes.

-- Adding a column takes ops_log's ACCESS EXCLUSIVE lock for a moment. The
-- previous build may be in a command's transaction, so the wait is capped:
-- past 3 seconds this migration rolls back and db.Migrate tries it again.
SET LOCAL lock_timeout = '3s';

-- The caller's op token; NULL on every row not written for one.
ALTER TABLE ops_log ADD COLUMN op_id text;
-- false: the op ran and changed nothing (already held, already banned, the
-- same close again), or an `ops cancel` row. Metadata only: the constant
-- default fills no row.
ALTER TABLE ops_log ADD COLUMN changed boolean NOT NULL DEFAULT true;

-- One row per op: this index alone decides whether an op was used. Partial,
-- so it holds only the rows that carry a token (none yet) and builds at once.
CREATE UNIQUE INDEX ops_log_op_id ON ops_log (op_id) WHERE op_id IS NOT NULL;
