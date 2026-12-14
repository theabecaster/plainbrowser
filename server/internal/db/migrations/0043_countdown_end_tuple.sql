-- Store countdown end publication flag and complete detached channel final
-- content tuple (e, z, w) so non-end publishes are suppressed once an end is
-- stored and detached purge retries reuse the exact tuple unchanged
-- (docs/research/chat-timer-plan.md §13.5 rows 9-10, "The publisher").
--
-- NUMBER 0043, the next free number after 0042_countdown_purge_key.
--
-- Additive only: the old build never reads or writes these columns.

SET LOCAL lock_timeout = '3s';

ALTER TABLE countdowns ADD COLUMN published_end boolean NOT NULL DEFAULT false;

ALTER TABLE countdown_channels ADD COLUMN final_e bigint;
ALTER TABLE countdown_channels ADD COLUMN final_z smallint;
