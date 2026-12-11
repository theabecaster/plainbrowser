-- Why a session ended, for the phone that still holds its token (review B3, M12, M14;
-- docs/messages-auth.md §7.6). A phone whose session another phone ended (Messages set up again
-- with a new account key, or the device removed from the list) or whose account was deleted
-- learns why on its next call, instead of a bare "Sign in again". Only the token's hash is kept,
-- and only as long as a session can live (90 days); the daily sweep removes older rows.
CREATE TABLE ended_sessions (
    token_hash bytea PRIMARY KEY,
    reason     text NOT NULL CHECK (reason IN ('device_replaced', 'device_removed', 'account_deleted')),
    ended_at   timestamptz NOT NULL
);
CREATE INDEX ended_sessions_ended_at ON ended_sessions (ended_at);
