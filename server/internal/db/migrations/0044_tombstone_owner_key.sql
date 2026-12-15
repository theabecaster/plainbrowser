-- A tombstone tag is held by each ban that names it: the key becomes
-- (tag, account_id), so two banned accounts whose sign-in methods share a tag
-- (two email aliases with one canonical form, auth/email.go emailTags) each
-- keep their own row, and lifting one ban never lifts the other's block.
-- Before this, the tag alone was the key: the second ban's insert did nothing
-- and a restore moved the row to whichever object came last, so an unban of
-- that account deleted the tag while the other ban still stood
-- (docs/feedback.md, "one tombstone tag shared by two banned accounts").
--
-- A lookup by tag alone (sign-up, sign-in and link: EXISTS ... WHERE tag = $1)
-- is still one index probe, on the new key's leading column, and is true while
-- any banned account holds the tag. Every per-account read and delete (unban,
-- the restore step, reconcile_bans, the ban counts) gets an index of its own.
--
-- Deploy overlap (docs/messages-prod-deploy.md §9): the previous build reads
-- tombstones by tag or by account and deletes them by account; all of that
-- works on the new key. Its two inserts name ON CONFLICT (tag), which no longer
-- matches a unique index and is refused (42P10) before it writes anything:
-- one is the ban command (step 6: no moderation command during the overlap),
-- the other the restore step, which runs only at a start, after the
-- migrations, and the previous build cannot start on this schema.
--
-- One transaction: there is never a moment without a key. The table is small
-- (one row per sign-in method of a banned account); the exclusive lock lasts
-- while the new key's index builds, and its wait is capped like 0018's.

SET LOCAL lock_timeout = '3s';

ALTER TABLE tombstones DROP CONSTRAINT tombstones_pkey;
ALTER TABLE tombstones ADD CONSTRAINT tombstones_pkey PRIMARY KEY (tag, account_id);
CREATE INDEX tombstones_account ON tombstones (account_id);
