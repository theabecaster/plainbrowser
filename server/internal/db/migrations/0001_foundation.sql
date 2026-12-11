-- Foundation: counters for rate limits.

-- Auth rate limits (auth §11): fixed windows shared by every process.
-- key is an account id, a credential tag or the HMAC of a source address;
-- raw addresses are never stored.
CREATE TABLE rate_limits (
    bucket       text        NOT NULL,
    key          bytea       NOT NULL,
    window_start timestamptz NOT NULL,
    window_end   timestamptz NOT NULL,
    n            integer     NOT NULL,
    PRIMARY KEY (bucket, key, window_start)
);
CREATE INDEX rate_limits_window_end ON rate_limits (window_end);

-- Moderation limits (moderation 4.2): one row per account, kind and fixed
-- UTC-aligned window, written in the transaction that performs the action
-- while it holds the account's account_guard row.
CREATE TABLE rate_counters (
    account_id   uuid        NOT NULL,
    kind         text        NOT NULL,
    window_start timestamptz NOT NULL,
    n            integer     NOT NULL,
    PRIMARY KEY (account_id, kind, window_start)
);
CREATE INDEX rate_counters_window_start ON rate_counters (window_start);
