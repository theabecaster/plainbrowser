-- One redraw push some seconds after each push-to-start (countdown-card-closed, 2026-12-15): the
-- card's own content again with a new stamp, priority 5, so a card drawn before its phone wrote
-- the words (the notification extension, or a woken Plain) draws them. It carries nothing the
-- start did not. A new job kind, one per started countdown.
--
-- Additive: the kind's list gains 'redraw', and the one-pending-job index covers it. An older
-- server never inserts the kind; one that claims a redraw left by a newer one fails it (unknown kind)
-- until its expiry, sending nothing.

SET LOCAL lock_timeout = '3s';
-- The table is small (a job row per countdown event, swept with its countdown): the check and the
-- index build take well under a second; the statement bound keeps a surprise from holding writes.
SET LOCAL statement_timeout = '30s';

ALTER TABLE countdown_jobs DROP CONSTRAINT countdown_jobs_kind_check;
ALTER TABLE countdown_jobs ADD CONSTRAINT countdown_jobs_kind_check
    CHECK (kind IN ('start', 'update', 'zero', 'end', 'purge', 'redraw'));
DROP INDEX countdown_jobs_one_timer;
CREATE UNIQUE INDEX countdown_jobs_one_timer ON countdown_jobs (key, kind)
    WHERE done_at IS NULL AND kind IN ('zero', 'end', 'start', 'redraw');
