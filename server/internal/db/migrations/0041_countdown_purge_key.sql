-- Retain the anonymous countdown key on countdown_channels across teardown
-- (account deletion, expiry sweep) so purge broadcasts and channel deletions
-- serialize under the countdown's publish advisory lock (§13.5 row 9).
--
-- NUMBER 0041, the next free number after 0040_countdown_activity_tag.
--
-- Additive only: the old build never reads or writes this column.

SET LOCAL lock_timeout = '3s';

ALTER TABLE countdown_channels ADD COLUMN publish_key text;
UPDATE countdown_channels SET publish_key = key WHERE key IS NOT NULL AND publish_key IS NULL;
