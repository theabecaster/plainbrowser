-- Package status (docs/messages-api.md §16b): one cache row per tracking code the
-- aggregator tracks for anyone. The code itself is never stored: key is
-- HMAC-SHA256 of it under a key derived from PLAIN_RATE_KEY. No account id, no
-- device id, no address: the server keeps no list of who tracks what. The
-- packages_sweep job stops the aggregator's tracking and deletes the row 7 days
-- after delivery, after 14 days nobody asked, or 60 days after registration.
-- Additive: older builds never read it.
SET LOCAL lock_timeout = '5s';

CREATE TABLE package_status (
    key           bytea PRIMARY KEY CHECK (length(key) = 32),
    provider      text NOT NULL,
    -- The aggregator's own id for its tracking ('' when it refused the code).
    tracking_id   text NOT NULL,
    status        text NOT NULL,
    -- The last normalized answer without the code (wire §16b "A package entry").
    entry         jsonb NOT NULL,
    registered_at timestamptz NOT NULL,
    asked_at      timestamptz NOT NULL,
    checked_at    timestamptz NOT NULL,
    updated_at    timestamptz NOT NULL,
    delivered_at  timestamptz,
    -- forget, or the sweep, could not reach the aggregator: the next sweep
    -- tries to stop it again. The entry is cleared then.
    stop_pending  boolean NOT NULL DEFAULT false
);
CREATE INDEX package_status_asked ON package_status (asked_at);
CREATE INDEX package_status_registered ON package_status (registered_at);
CREATE INDEX package_status_sweep ON package_status (delivered_at) WHERE delivered_at IS NOT NULL;
CREATE INDEX package_status_stop ON package_status (stop_pending) WHERE stop_pending;
