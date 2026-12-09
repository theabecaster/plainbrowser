-- A new device's journey (docs/research/key-recovery-design.md, step 1b).
--
-- start_fresh_mail: one row per account-key replacement ("Start Fresh"),
-- written in the replacing transaction, so a replayed request never writes
-- a second one. The start_fresh_mail job sends one short email to the
-- account's address (never a review address), counted against the daily
-- send budget, and deletes the row whether or not the send worked: the
-- notice is best effort, never retried into a storm.
CREATE TABLE start_fresh_mail (
    account_id uuid NOT NULL,
    started_at timestamptz NOT NULL,
    claimed_at timestamptz,
    PRIMARY KEY (account_id, started_at)
);
