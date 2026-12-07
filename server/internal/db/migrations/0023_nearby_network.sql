-- People Nearby by network (docs/research/nearby.md, wire §8A "around"): a phone on the view that
-- is on Wi-Fi asks who else on the view is behind the same address. The row of its live token
-- keeps a keyed hash of that address (IPv4, or IPv6's /64; HMAC under the rate key, never the
-- address) and when it was seen, for as long as the row lives. Additive and safe during the
-- deploy overlap: the old build never reads or writes the columns, and its rows stay NULL
-- (never matched).
SET LOCAL lock_timeout = '5s';

ALTER TABLE nearby_presence ADD COLUMN network bytea, ADD COLUMN network_at timestamptz;
CREATE INDEX nearby_presence_network ON nearby_presence (network) WHERE network IS NOT NULL;
