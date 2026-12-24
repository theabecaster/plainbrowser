-- The history caps count what a record costs on disk, and the whole server's total is a running
-- sum (review round 2, server minors; docs/messages-account-data.md §5).
--
-- The deploy overlap: the previous build may be writing history_logs. Its writes are held back
-- from here to the commit, so no upload lands between the backfill below and the trigger and
-- escapes the total. The wait for the lock is capped as in 0018, and db.Migrate retries.
-- Uploads the previous build makes after the commit count blob bytes only (it knows no
-- overhead): a drift of 256 bytes a record for the minutes of the overlap, accepted.
SET LOCAL lock_timeout = '3s';
LOCK TABLE history_logs IN SHARE ROW EXCLUSIVE MODE;

-- 1. A record is charged its blob plus a fixed 256 bytes for its row: the heap tuple and its
--    header, the account id, pos and record id, and its entries in the two indexes
--    (devices.historyRowOverhead says the same). history_logs.bytes holds the charged sum.
UPDATE history_logs l SET bytes = coalesce(
    (SELECT sum(octet_length(r.blob) + 256) FROM history_records r WHERE r.account_id = l.account_id), 0);

-- 2. The server's total, in 16 shards by the account id's last byte. A trigger moves the shard of
--    the account whose bytes changed, in the same transaction, so an upload neither waits on one
--    global lock nor sums every account's row; the cap check sums 16 rows.
CREATE TABLE history_space (
    shard smallint PRIMARY KEY CHECK (shard BETWEEN 0 AND 15),
    bytes bigint NOT NULL DEFAULT 0
);
INSERT INTO history_space (shard, bytes)
SELECT s, coalesce((SELECT sum(l.bytes) FROM history_logs l WHERE (get_byte(uuid_send(l.account_id), 15) & 15) = s), 0)
FROM generate_series(0, 15) AS s;

CREATE FUNCTION history_space_track() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    delta bigint;
    acct uuid;
BEGIN
    IF TG_OP = 'INSERT' THEN
        delta := NEW.bytes; acct := NEW.account_id;
    ELSIF TG_OP = 'DELETE' THEN
        delta := -OLD.bytes; acct := OLD.account_id;
    ELSE
        delta := NEW.bytes - OLD.bytes; acct := NEW.account_id;
    END IF;
    IF delta <> 0 THEN
        UPDATE history_space SET bytes = bytes + delta WHERE shard = (get_byte(uuid_send(acct), 15) & 15);
    END IF;
    RETURN NULL;
END
$$;

CREATE TRIGGER history_space_track AFTER INSERT OR DELETE OR UPDATE OF bytes ON history_logs
    FOR EACH ROW EXECUTE FUNCTION history_space_track();
