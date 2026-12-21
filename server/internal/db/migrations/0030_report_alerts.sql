-- Report alerts (docs/messages-moderation.md §6.1a): an email to the
-- operator for new reports, coalesced, and a daily digest of open ones.
-- Additive only: the old build never reads these columns or the table, and
-- a report it stores during the deploy overlap has alerted_at NULL, so the
-- new build's job mails it.

-- Adding a column takes each table's ACCESS EXCLUSIVE lock for a moment. The old build may be
-- in a report's transaction, so the wait is capped: past 3 seconds this migration rolls back and
-- db.Migrate tries it again, instead of queueing reports behind it.
SET LOCAL lock_timeout = '3s';

-- When the alert mail that named the report went. NULL: not mailed yet.
ALTER TABLE reports ADD COLUMN alerted_at timestamptz;
ALTER TABLE comment_reports ADD COLUMN alerted_at timestamptz;
ALTER TABLE ai_reports ADD COLUMN alerted_at timestamptz;

-- One row: the alert mail's pace and its retries, and the last digest.
CREATE TABLE report_alert_state (
    one         boolean PRIMARY KEY DEFAULT true CHECK (one),
    sent_at     timestamptz,                 -- the last alert mail that went
    day         date,                        -- the UTC day day_count counts
    day_count   integer NOT NULL DEFAULT 0,  -- alert mails sent that day
    failures    integer NOT NULL DEFAULT 0,  -- failed sends in a row
    next_try_at timestamptz,                 -- no send before this after a failure
    digest_on   date                         -- the UTC day whose digest went
);
INSERT INTO report_alert_state DEFAULT VALUES;
