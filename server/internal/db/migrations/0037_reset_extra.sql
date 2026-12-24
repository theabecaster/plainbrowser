-- Owner always gets one more (docs/messages-auth.md §7.8), branch reset-extra. Its own file: 0036
-- (new-device-journey) may be applied before this lands, and an applied migration never changes.
-- Renumber at merge if another lane took 0037 first.
--
-- After 3 Start Freshes in 24 hours, one more is allowed from a phone whose Messages the first
-- Start Fresh of the run ended. The server keeps whether an ended session had Messages set up
-- (bound to a device: only the account key's holder binds one) and which Start Fresh was that one
-- more. Both columns have constant defaults: no table rewrite; wait at most 3 s for the lock.
--
-- retired_account_keys' primary key becomes (account_id, account_key) so one account retiring a
-- key never causes ON CONFLICT DO NOTHING to drop another account's replacement record (every
-- replacement stays in its account's run); a separate index on account_key keeps the global
-- retired-key check fast.
SET LOCAL lock_timeout = '3s';

ALTER TABLE ended_sessions ADD COLUMN bound boolean NOT NULL DEFAULT false;
ALTER TABLE retired_account_keys ADD COLUMN extra boolean NOT NULL DEFAULT false;
ALTER TABLE retired_account_keys
    DROP CONSTRAINT retired_account_keys_pkey,
    ADD PRIMARY KEY (account_id, account_key);
CREATE INDEX retired_account_keys_account_key ON retired_account_keys (account_key);
