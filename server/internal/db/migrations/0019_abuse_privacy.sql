-- Review round 2, package 8 (abuse limits and privacy). Safe on a live database while the old
-- build still serves: it adds a table and a nullable column the old build never reads, drops a
-- table no build since 0015 uses, and clears links to accounts that no longer exist. Every
-- lock is short; lock_timeout keeps writers from queueing behind a wait, and db.Migrate tries a
-- timed-out migration again (as 0018).
SET LOCAL lock_timeout = '5s';

-- Group requests an account deleted (a leave while still a request), per account that asked.
-- After 3, that account cannot add it to a group again, as M17 stopped DM requests (moderation
-- 4.1). No foreign keys, like accepted: a key check would lock an accounts row after the
-- commit's identity locks, the reverse of Delete Account's order. A row goes with either
-- account (devices.DeleteAccountData), and the daily expire_reports job sweeps a row whose
-- account went in a build that did not know the table.
CREATE TABLE group_declines (
    account_id uuid NOT NULL,
    requester  uuid NOT NULL,
    n          integer NOT NULL CHECK (n > 0),
    PRIMARY KEY (account_id, requester)
);
CREATE INDEX group_declines_requester ON group_declines (requester);

-- A pending case keeps the deleted account's handle only as a keyed hash (moderation 7.5):
-- handle_tag replaces handle, which only a row the old build writes during the deploy holds.
ALTER TABLE pending_cases ADD COLUMN handle_tag bytea;

-- The legacy one-code-per-address table (0013), replaced by email_purpose_codes in 0015. No
-- build since then reads or writes it; its rows are addresses kept for nothing.
DROP TABLE IF EXISTS email_codes;

-- Used invites keep no link to an account that was deleted: the invitee's id goes, and a
-- deleted inviter's invites go (Delete Account does both from now on).
UPDATE invites SET used_by = NULL
    WHERE used_by IS NOT NULL AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = invites.used_by);
DELETE FROM invites
    WHERE inviter IS NOT NULL AND NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = invites.inviter);
