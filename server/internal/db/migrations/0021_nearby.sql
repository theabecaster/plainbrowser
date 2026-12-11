-- People Nearby (docs/research/nearby.md, wire §8A). A phone with the Passport's nearby view open
-- broadcasts a random 16-byte token over Bluetooth and puts SHA-256 of it here, with a card
-- sealed under a key only the token gives (the server never reads the name in it). A row lives
-- 10 minutes; Done ends it at once (ended), and the row stays until it is swept so its id can't
-- be taken by someone who heard the token. Additive: the old build never reads it.
SET LOCAL lock_timeout = '5s';

-- No foreign key, like group_declines: Delete Account removes the account's rows itself
-- (devices.DeleteAccountData), and the expire_nearby job sweeps the rest.
CREATE TABLE nearby_presence (
    id         bytea PRIMARY KEY CHECK (length(id) = 32),
    account_id uuid NOT NULL,
    card       bytea NOT NULL,
    expires_at timestamptz NOT NULL,
    ended      boolean NOT NULL DEFAULT false
);
CREATE INDEX nearby_presence_account ON nearby_presence (account_id);
CREATE INDEX nearby_presence_expires ON nearby_presence (expires_at);
