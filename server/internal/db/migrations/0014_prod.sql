-- Production readiness (docs/research/messages-review-2026-12-05.md, package 1).

-- M21: an address holds one live code per purpose, so a sign-in someone
-- else starts never replaces the code a signed-in user asked for to
-- confirm Delete Account.
ALTER TABLE email_codes DROP CONSTRAINT email_codes_pkey;
ALTER TABLE email_codes ADD PRIMARY KEY (email, purpose);

-- M20: the account cap counts accounts with a handle. An account that
-- never picked one holds no place, so sign-ups that stop at the handle
-- step cannot fill the cap.
UPDATE account_counter SET n = (SELECT count(*) FROM accounts WHERE state = 'active');

-- The global storage budget (wire §9): the bytes the bucket holds are the
-- sizes of rows whose objects are not gone yet.
CREATE INDEX attachments_stored ON attachments (size) WHERE objects_gone_at IS NULL;
