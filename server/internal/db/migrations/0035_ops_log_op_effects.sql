-- The effects a bucket write's claim was confirmed with (docs/moderation-cli.md,
-- "Dry runs"): the --expect-effects digest of its first attempt, or NULL when
-- it was sent without one. A resume of the claim must send the same digest,
-- compared under the op's lock before any mark, fence or bucket change. NULL
-- on every other row. Additive only: the previous build's inserts do not
-- name it.

-- Adding a column takes ops_log's ACCESS EXCLUSIVE lock for a moment. The
-- previous build may be in a command's transaction, so the wait is capped:
-- past 3 seconds this migration rolls back and db.Migrate tries it again.
SET LOCAL lock_timeout = '3s';

ALTER TABLE ops_log ADD COLUMN op_effects text;
