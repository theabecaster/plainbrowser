-- Performance indexes for push token deduplication, comment likes pagination,
-- and push job sender cleanup.
--
-- Numbered 0039 by landing order on dev; rename to 0043_perf_indexes.sql if
-- countdowns (0039-0042) merges onto dev first.
--
-- Cap lock waits so deploy-overlap writes on live tables retry cleanly in
-- db.Migrate instead of queuing behind a long write.
SET LOCAL lock_timeout = '3s';

CREATE INDEX IF NOT EXISTS devices_push_token ON devices (push_token) WHERE push_token IS NOT NULL;
CREATE INDEX IF NOT EXISTS comment_likes_account_at ON comment_likes (account_id, at DESC, comment_id DESC);
CREATE INDEX IF NOT EXISTS push_jobs_sender ON push_jobs (sender) WHERE sender IS NOT NULL;
