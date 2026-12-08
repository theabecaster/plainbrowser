-- Forgotten history ids carry when they were forgotten (2026-12-08, delete-for-me-account). The
-- per-account budget of forgotten ids (200,000) was a dead end: the count never went down, and
-- past it every forget, unsend included, answered 507 and deleted nothing. Now a forget at the
-- budget first drops the account's ids forgotten more than 90 days ago (past the queue's 30-day
-- row life and the 35-day snapshot re-upload window), and if it is still full it deletes the
-- records anyway without remembering the new ids. Rows already here count from this migration.
--
-- Additive: an older build never reads the column, and its inserts take the default. Adding a
-- column with a stable default rewrites nothing; the index build holds writes to this table only,
-- capped at 3 seconds of waiting like 0018 (db.Migrate tries again).
SET LOCAL lock_timeout = '3s';
ALTER TABLE history_forgotten ADD COLUMN forgotten_at timestamptz NOT NULL DEFAULT now();
CREATE INDEX history_forgotten_on_age ON history_forgotten (account_id, forgotten_at);
