-- Plain Team for every account (owner, 2026-12-16: "all users should have plain team as a thread
-- on messages"): a greeting that could not be done is expired, never cancelled, and is tried
-- again once a day while its account can be welcomed. armed_at is when the current series of
-- tries began (NULL: at created_at), so the watchdog's two hours count from the new series, and
-- created_at keeps counting the day's backfill cap.
--
-- Additive: one nullable column, no default, no rewrite. An older build never reads or writes it,
-- and its own statements name their columns, so it serves on this schema during the overlap
-- (its greetings get NULL, which means created_at).

SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE team_greetings ADD COLUMN armed_at timestamptz;
