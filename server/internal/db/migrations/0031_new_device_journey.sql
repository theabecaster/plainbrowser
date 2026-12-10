-- A new device's journey (docs/research/key-recovery-design.md, step 1b).
--
-- The devices change below takes a brief exclusive lock: wait at most 3 s for
-- it, then the migration runner retries (55P03), never a queue behind it.
SET LOCAL lock_timeout = '3s';
--
-- start_fresh_mail: one row per account-key replacement ("Start Fresh"),
-- written in the replacing transaction, so a replayed request never writes
-- a second one. The start_fresh_mail job sends one short email to the
-- account's address (never a review address), counted against the daily
-- send budget. A row stays until its email is sent (or cannot be: no address,
-- a review address, the account gone): a send that fails (the budget, the
-- mail provider, a restart mid-send) is tried again later, each wait twice
-- the last, a few times, never in a storm. next_at: when it may be tried
-- (NULL: now); attempts: tries so far.
CREATE TABLE start_fresh_mail (
    account_id uuid NOT NULL,
    started_at timestamptz NOT NULL,
    attempts int NOT NULL DEFAULT 0,
    next_at timestamptz,
    PRIMARY KEY (account_id, started_at)
);

-- device_joins: Use Another Device (key-recovery-design §4.4, §4.5). A new
-- device (unbound session) registers a join; a signed-in device of the same
-- account, after its person scans the new device's code and taps Allow,
-- writes the account key sealed to the new device (HPKE, PSK from the code:
-- the server cannot open it). The new device reads it until it enrolls,
-- cancels or the 10 minutes end. Rows never outlive their expiry by more
-- than the minute job.
CREATE TABLE device_joins (
    join_id    bytea PRIMARY KEY CHECK (length(join_id) = 16),
    account_id uuid NOT NULL,
    session_id uuid NOT NULL,
    kind       smallint NOT NULL CHECK (kind IN (1, 2)),
    commit     bytea NOT NULL CHECK (length(commit) = 32),
    enc        bytea CHECK (enc IS NULL OR length(enc) = 32),
    blob       bytea CHECK (blob IS NULL OR length(blob) BETWEEN 16 AND 512),
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    -- An answer is the sealed key and its encapsulation together, or nothing.
    CHECK ((enc IS NULL) = (blob IS NULL))
);
CREATE INDEX device_joins_session ON device_joins (session_id);
CREATE INDEX device_joins_account ON device_joins (account_id);
-- The minute job's sweep of expired joins.
CREATE INDEX device_joins_expires ON device_joins (expires_at);

-- A device that can scan a join code (a build with Use Another Device).
-- Older builds never set it, so can_join says "update" until one does.
ALTER TABLE devices ADD COLUMN supports_joins boolean NOT NULL DEFAULT false;

-- Owner always gets one more (auth §7.8): after 3 Start Freshes in 24 hours,
-- one more is allowed from a phone whose Messages the first Start Fresh of the run ended. The
-- server keeps whether an ended session had Messages set up (bound to a device: only the
-- account key's holder binds one) and which Start Fresh was that one more. Both are constant
-- defaults: no table rewrite.
ALTER TABLE ended_sessions ADD COLUMN bound boolean NOT NULL DEFAULT false;
ALTER TABLE retired_account_keys ADD COLUMN extra boolean NOT NULL DEFAULT false;
