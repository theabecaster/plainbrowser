-- The unique index on ops_log's op token (0033): it alone decides whether a
-- token was used (docs/moderation-cli.md, "Writes with --json").
--
-- Its own migration, apart from 0033's columns: 0033 holds ops_log's ACCESS
-- EXCLUSIVE lock only for its two metadata-only column adds, and this one
-- holds SHARE (writes wait, reads go on) only while the index is built.
-- CREATE INDEX CONCURRENTLY cannot run here: db.Migrate runs each migration
-- in a transaction with its bookkeeping row. The plain build is cheap: the
-- index is partial, so it holds no row yet (the previous build writes no
-- token), and the build scans ops_log once; ops_log keeps a year of operator
-- commands (devices' retention), a small table. A previous build's log write
-- waits for the scan; the cap below keeps this migration from queueing
-- behind a long write of that build: past 3 seconds it rolls back and
-- db.Migrate tries it again.
SET LOCAL lock_timeout = '3s';

CREATE UNIQUE INDEX ops_log_op_id ON ops_log (op_id) WHERE op_id IS NOT NULL;
