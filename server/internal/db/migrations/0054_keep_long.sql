-- Long keeping (docs/messages-api.md §6): a device that asks keeps its queue
-- for 26 weeks.
--
-- Additive only: constant defaults and NULL, so no table is rewritten, and the
-- older build's inserts name none of the columns. keep_long lies on the queue's
-- row, which goes when the device is signed out or removed. The tables come in
-- the order a bundle locks them.

SET LOCAL lock_timeout = '3s';

ALTER TABLE prekeys
    ADD COLUMN stored_at timestamptz;   -- NULL: stored by an older build

ALTER TABLE device_queues
    ADD COLUMN keep_long boolean NOT NULL DEFAULT false;

ALTER TABLE queue_rows
    ADD COLUMN from_request boolean NOT NULL DEFAULT false;  -- an envelope of a group the account held as a request when it came
