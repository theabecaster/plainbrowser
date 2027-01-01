-- Long keeping (docs/messages-api.md §6): a device that asks keeps its queue
-- for 26 weeks.
--
-- Additive only: a constant default and NULL, so no table is rewritten, and the
-- older build's inserts name neither column. keep_long lies on the queue's row,
-- which goes when the device is signed out or removed.

SET LOCAL lock_timeout = '3s';

ALTER TABLE device_queues
    ADD COLUMN keep_long boolean NOT NULL DEFAULT false;

ALTER TABLE prekeys
    ADD COLUMN stored_at timestamptz;   -- NULL: stored by an older build
