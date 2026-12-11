-- counted: the bundle is a message that counts (notify normal or ping to
-- someone); reactions and silent messages are not "counted messages", so
-- they never make a group busy (push contract).
ALTER TABLE sent_bundles ADD COLUMN counted boolean NOT NULL DEFAULT false;
DROP INDEX sent_bundles_recent;
CREATE INDEX sent_bundles_recent ON sent_bundles (conversation_id, accepted_at) WHERE counted;
