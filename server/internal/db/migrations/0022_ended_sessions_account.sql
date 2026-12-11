-- A phone that shows "Sign in again" learns when its account is later deleted (review N15;
-- docs/messages-auth.md §7.7). A session another phone ended (device_replaced, device_removed)
-- keeps its account's id beside its token hash; Delete Account turns those rows into
-- account_deleted and clears the id, so the phone's next check with its old token erases what it
-- holds. Additive and safe during the deploy overlap: the old build inserts rows without the
-- column (NULL, never matched) and never reads it.
SET LOCAL lock_timeout = '5s';

ALTER TABLE ended_sessions ADD COLUMN account_id uuid;
CREATE INDEX ended_sessions_account ON ended_sessions (account_id) WHERE account_id IS NOT NULL;

-- The same for a deletion the old build makes during the deploy overlap, which knows nothing of
-- the column: the account row's delete turns the rows over and clears the id. The new build does
-- it first in its own transaction (with its own clock), so this finds nothing then.
CREATE FUNCTION ended_sessions_account_gone() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE ended_sessions SET reason = 'account_deleted', ended_at = now(), account_id = NULL
        WHERE account_id = OLD.id;
    RETURN OLD;
END $$;
CREATE TRIGGER accounts_ended_sessions AFTER DELETE ON accounts
    FOR EACH ROW EXECUTE FUNCTION ended_sessions_account_gone();
