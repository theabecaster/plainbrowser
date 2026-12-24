-- Moderation and operations (docs/messages-moderation.md §5 to §9,
-- docs/messages-operations.md §7, §9.5).

-- The owner's accounts: the one source of the role (auth §5.6). Written
-- only by `plain-server moderators add`.
CREATE TABLE moderators (
    account_id uuid PRIMARY KEY,
    since      timestamptz NOT NULL
);

-- Reports as received (moderation 5.2). The request is kept whole; items
-- are verified each time the report is shown, never at receipt.
CREATE TABLE reports (
    reporter        uuid NOT NULL,          -- the reporter's account id; kept after its deletion
    report_id       uuid NOT NULL,
    reporter_device uuid NOT NULL,
    conversation_id uuid NOT NULL,
    category        integer NOT NULL,
    manifest_hash   bytea NOT NULL,         -- SHA-256 of the signed bytes
    request         bytea NOT NULL,         -- the request body as received
    reported        uuid[] NOT NULL,        -- reported_account_ids
    items           integer NOT NULL,
    state           text NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'closed')),
    outcome         text,
    note            text,
    hold            boolean NOT NULL DEFAULT false,
    hold_reason     text,
    hold_released_at timestamptz,          -- when a hold was last lifted
    received_at     timestamptz NOT NULL,
    closed_at       timestamptz,
    reminded_at     timestamptz,
    PRIMARY KEY (reporter, report_id)
);
CREATE UNIQUE INDEX reports_id ON reports (report_id);
CREATE INDEX reports_open ON reports (received_at) WHERE state = 'open';
CREATE INDEX reports_reported ON reports USING gin (reported);

-- The tags of an account that deleted itself while an open report named
-- it (moderation 7.5).
CREATE TABLE pending_cases (
    account_id uuid PRIMARY KEY,
    tags       bytea[] NOT NULL,
    handle     text,
    created_at timestamptz NOT NULL
);

CREATE TABLE sanctions (
    id         bigserial PRIMARY KEY,
    account_id uuid NOT NULL,
    kind       text NOT NULL CHECK (kind IN ('ban', 'unban')),
    rule       integer,
    report_id  uuid,
    at         timestamptz NOT NULL
);
CREATE INDEX sanctions_account ON sanctions (account_id);

-- Every plain-server command that changes or reads moderation state. It
-- holds no message text.
CREATE TABLE ops_log (
    id         bigserial PRIMARY KEY,
    at         timestamptz NOT NULL,
    command    text NOT NULL,
    account_id uuid,
    report_id  uuid,
    rule       integer,
    note       text
);

-- When the last owner push for a new report went (at most one per 10
-- minutes, moderation 6.1).
ALTER TABLE settings ADD COLUMN report_push_at timestamptz;

-- One row: which database this is and its last minute of life
-- (operations 7.3).
CREATE TABLE server_state (
    one        boolean PRIMARY KEY DEFAULT true CHECK (one),
    db_host    text NOT NULL,
    restore_id uuid,
    tick       timestamptz NOT NULL,
    seq_floor  bigint NOT NULL DEFAULT 0
);

CREATE TABLE restores (
    restore_id  uuid PRIMARY KEY,
    at          timestamptz NOT NULL,
    tick_before timestamptz NOT NULL,
    k           integer NOT NULL
);
