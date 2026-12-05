-- Site Comments (docs/research/site-comments.md §11): one public thread per
-- host, on the Messages server.

-- No comment table has a foreign key to accounts: a foreign key would take
-- an implicit share lock on the account row inside a transaction that
-- already holds the guard, against auth's order (account row, then guard).
-- Delete Account and the ban remove or rewrite the rows themselves.
CREATE TABLE comments (
    id            uuid PRIMARY KEY,                 -- the device's UUIDv7; also the retry key
    host          text NOT NULL,                    -- the host key (§4)
    parent_id     uuid REFERENCES comments (id) ON DELETE CASCADE,  -- NULL: top-level
    reply_to      uuid,                             -- the account replied to; replies only
    account_id    uuid,                             -- NULL once a deleted root's author is gone
    body          text,                             -- NULL for "Deleted comment" and a cleared one
    body_hash     bytea NOT NULL,                   -- SHA-256 of what was posted, for retries
    state         text NOT NULL CHECK (state IN ('visible', 'held', 'removed', 'deleted')),
    author_tag    bytea,                            -- 4 bytes (§5); NULL when account_id is NULL
    like_count    integer NOT NULL DEFAULT 0,
    reply_count   integer NOT NULL DEFAULT 0,       -- visible replies
    created_at    timestamptz NOT NULL,
    last_reply_at timestamptz NOT NULL,             -- top-level only
    expires_at    timestamptz                       -- top-level only
);
CREATE INDEX comments_top     ON comments (host, created_at DESC, id DESC) WHERE parent_id IS NULL;
CREATE INDEX comments_replies ON comments (parent_id, created_at, id) WHERE parent_id IS NOT NULL;
CREATE INDEX comments_expiry  ON comments (expires_at) WHERE parent_id IS NULL;
CREATE INDEX comments_author  ON comments (account_id);
CREATE INDEX comments_dup     ON comments (account_id, host, created_at);

CREATE TABLE comment_likes (
    comment_id uuid NOT NULL REFERENCES comments (id) ON DELETE CASCADE,
    account_id uuid NOT NULL,
    at         timestamptz NOT NULL,
    PRIMARY KEY (comment_id, account_id)
);
CREATE INDEX comment_likes_account ON comment_likes (account_id);

-- A report keeps a copy of the text, the author and the host, so a deletion
-- by the author cannot erase the evidence. One per reporter per comment.
CREATE TABLE comment_reports (
    id               uuid PRIMARY KEY,
    comment_id       uuid NOT NULL,
    reporter         uuid NOT NULL,
    category         smallint NOT NULL,
    note             text,
    host             text NOT NULL,
    author           uuid,
    body_copy        text NOT NULL,
    created_at       timestamptz NOT NULL,
    state            text NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'closed')),
    outcome          text,
    closed_at        timestamptz,
    hold             boolean NOT NULL DEFAULT false,
    hold_reason      text,
    hold_released_at timestamptz,
    UNIQUE (comment_id, reporter)
);
CREATE INDEX comment_reports_open ON comment_reports (created_at) WHERE state = 'open';
CREATE INDEX comment_reports_author ON comment_reports (author) WHERE state = 'open';

-- The owner's per-host switch. A row only where the owner set one; no row
-- means open.
CREATE TABLE comment_hosts (
    host       text PRIMARY KEY,
    state      text NOT NULL CHECK (state IN ('slow', 'off')),
    reason     text,
    changed_at timestamptz NOT NULL
);

-- The global list of sites whose owners asked for Site Comments off.
CREATE TABLE comment_optouts (
    host         text PRIMARY KEY,
    requested_at timestamptz NOT NULL,
    note         text
);

-- The global switch: on, read_only (no posts, replies or likes), off (no
-- reads either).
ALTER TABLE settings ADD COLUMN comments_mode text NOT NULL DEFAULT 'on'
    CHECK (comments_mode IN ('on', 'read_only', 'off'));

-- Per-host counters (moderation 4.2): scope is empty for the per-account
-- counters and the host for the per-host ones. The host-wide counter uses
-- the nil account id.
ALTER TABLE rate_counters ADD COLUMN scope text NOT NULL DEFAULT '';
ALTER TABLE rate_counters DROP CONSTRAINT rate_counters_pkey;
ALTER TABLE rate_counters ADD PRIMARY KEY (account_id, kind, scope, window_start);
