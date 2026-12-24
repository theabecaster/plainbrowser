-- People Nearby by network (docs/research/nearby.md, wire §8A "around"): a phone on the view that
-- is on Wi-Fi asks who else on the view is behind the same address. The row of its live token
-- keeps a keyed hash of that address (IPv4, or IPv6's /64; HMAC under the rate key, never the
-- address) and when it was seen, for as long as the row lives. Additive and safe during the
-- deploy overlap: the old build never reads or writes the columns, and the trigger below clears
-- them on any row the old build ends.
SET LOCAL lock_timeout = '5s';

ALTER TABLE nearby_presence ADD COLUMN network bytea, ADD COLUMN network_at timestamptz;
CREATE INDEX nearby_presence_network ON nearby_presence (network) WHERE network IS NOT NULL;

-- The old build ends, rotates and anonymizes rows without knowing the columns: during the deploy
-- overlap it could end a row the new build gave a network. Whoever writes, a row that is ended or
-- belongs to no account keeps no network.
CREATE FUNCTION nearby_presence_forget_network() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.ended OR NEW.account_id = '00000000-0000-0000-0000-000000000000' THEN
        NEW.network := NULL;
        NEW.network_at := NULL;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER nearby_presence_forget_network BEFORE INSERT OR UPDATE ON nearby_presence
    FOR EACH ROW EXECUTE FUNCTION nearby_presence_forget_network();
