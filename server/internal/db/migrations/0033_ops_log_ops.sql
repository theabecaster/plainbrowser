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
-- same close again), or an `ops cancel` row. NULL: pending, an op whose
-- effect outside the database (the bucket) may have happened while no
-- transaction recorded it: in flight, or uncertain until it is run again
-- with its token (it resumes) or the account is checked. Metadata only: the
-- constant default fills no row, and the previous build's rows are true.
ALTER TABLE ops_log ADD COLUMN changed boolean DEFAULT true;
-- A pending op's arguments (a digest), so a run of it again with its token
-- resumes only the same effect.
ALTER TABLE ops_log ADD COLUMN op_args text;
-- On a claim: true once an attempt may have changed the bucket. Committed
-- before every bucket change, and only while the claim is pending, so a
-- claim that was finalized or removed never gets one after it; a claim
-- with it is never removed, and its op never records "no change". NULL on
-- every other row.
ALTER TABLE ops_log ADD COLUMN op_bucket boolean;
-- On a pending claim: the account its op resolved to, bound before any
-- bucket change, so a run of it again acts on that account or on none.
-- NULL once the claim is final (account_id says it then) and on every
-- other row; cleared with the account's log entries when it is deleted.
ALTER TABLE ops_log ADD COLUMN op_account uuid;

-- The token's unique index is 0034, a migration of its own: this one holds
-- the table's lock only for the column adds.
