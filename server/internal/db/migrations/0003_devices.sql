-- Devices, keys and queues (docs/messages-api.md §4 to §6,
-- docs/messages-protocol.md §5 to §7).

-- Lock 1 of the wire's lock order: one row per account, taken FOR UPDATE by
-- every limited action of that account.
CREATE TABLE account_guard (
    account_id uuid PRIMARY KEY
);

-- Lock 3: one row per account that published an identity. It outlives the
-- account (deleted_at) while its list history is kept.
CREATE TABLE account_identity (
    account_id   uuid PRIMARY KEY,
    account_key  bytea NOT NULL,
    list_version bigint NOT NULL,
    list_hash    bytea NOT NULL,
    deleted_at   timestamptz
);

-- A key that was replaced: every later list signed by it is refused.
CREATE TABLE retired_account_keys (
    account_key bytea PRIMARY KEY,
    account_id  uuid NOT NULL,
    retired_at  timestamptz NOT NULL
);

-- One chain of lists per account from version 1, across every key.
CREATE TABLE device_lists (
    account_id   uuid NOT NULL,
    version      bigint NOT NULL,
    dl           bytea NOT NULL,
    sig          bytea NOT NULL,
    published_at timestamptz NOT NULL,
    PRIMARY KEY (account_id, version)
);

-- Every device that ever appeared in a list. Rows are never deleted while
-- the list history is kept, so a device id never returns (protocol §4).
CREATE TABLE devices (
    device_id        uuid PRIMARY KEY,
    account_id       uuid NOT NULL,
    device_key       bytea NOT NULL,
    added_in         bigint NOT NULL,
    in_list          boolean NOT NULL DEFAULT true,  -- in the account's current list
    signed_out_at    timestamptz,                    -- dormant for good (wire §4)
    removed_at       timestamptz,                    -- a list removed it
    stream_gen       bigint NOT NULL DEFAULT 0,
    push_token       text,
    push_environment text,
    push_secret      bytea,
    push_filtering   boolean NOT NULL DEFAULT false
);
CREATE INDEX devices_account ON devices (account_id);

-- Lock 4.
CREATE TABLE prekeys (
    device_id  uuid NOT NULL,
    prekey_id  bytea NOT NULL,
    account_id uuid NOT NULL,
    pk         bytea NOT NULL,
    sig        bytea NOT NULL,
    not_before bigint NOT NULL,   -- Unix milliseconds, as signed
    not_after  bigint NOT NULL,
    retired_at timestamptz,
    watermark  bigint,            -- the device's last_q when it was retired
    PRIMARY KEY (device_id, prekey_id)
);
CREATE INDEX prekeys_window ON prekeys (device_id, not_before);
CREATE INDEX prekeys_unretired ON prekeys (not_after) WHERE retired_at IS NULL;

-- Lock 5: each live device's queue counter. The row exists exactly while
-- the device can receive: it goes when the device is signed out or removed.
CREATE TABLE device_queues (
    device_id       uuid PRIMARY KEY,
    account_id      uuid NOT NULL,
    last_q          bigint NOT NULL DEFAULT 0,
    acked_through   bigint NOT NULL DEFAULT 0,
    expired_through bigint NOT NULL DEFAULT 0
);
CREATE INDEX device_queues_account ON device_queues (account_id);

-- One queue per device across all its conversations, numbered from 1 by q,
-- contiguous. A withdrawn row becomes kind 'void' in place.
CREATE TABLE queue_rows (
    device_id       uuid NOT NULL,
    q               bigint NOT NULL,
    kind            text NOT NULL,
    at              timestamptz NOT NULL,
    conversation_id uuid,
    seq             bigint,
    sender_account  uuid,
    body            jsonb NOT NULL,   -- the row's other members
    PRIMARY KEY (device_id, q)
);
CREATE INDEX queue_rows_at ON queue_rows (at);
CREATE INDEX queue_rows_sender ON queue_rows (sender_account) WHERE kind = 'envelope';

-- Idempotency keys (wire §3): the effect and its answer commit together.
CREATE TABLE idempotency_keys (
    account_id   uuid NOT NULL,
    key          uuid NOT NULL,
    request_hash bytea NOT NULL,
    status       integer NOT NULL,
    response     bytea NOT NULL,
    created_at   timestamptz NOT NULL,
    PRIMARY KEY (account_id, key)
);
CREATE INDEX idempotency_keys_created ON idempotency_keys (created_at);

-- Conversations and their members, as far as device lists need them: who
-- shares a conversation with whom. Commits and bundles extend these.
CREATE TABLE conversations (
    id                 uuid PRIMARY KEY,
    kind               text NOT NULL CHECK (kind IN ('dm', 'group')),
    membership_version bigint NOT NULL,
    membership_hash    bytea NOT NULL,
    last_seq           bigint NOT NULL DEFAULT 0,
    created_at         timestamptz NOT NULL
);

CREATE TABLE conversation_members (
    conversation_id uuid NOT NULL REFERENCES conversations (id),
    account_id      uuid NOT NULL,
    role            text NOT NULL CHECK (role IN ('member', 'admin')),
    PRIMARY KEY (conversation_id, account_id)
);
CREATE INDEX conversation_members_account ON conversation_members (account_id);

CREATE TABLE commits (
    conversation_id uuid NOT NULL REFERENCES conversations (id),
    version         bigint NOT NULL,
    seq             bigint NOT NULL,
    commit          bytea NOT NULL,
    sig             bytea NOT NULL,
    commit_hash     bytea NOT NULL,
    at              timestamptz NOT NULL,
    PRIMARY KEY (conversation_id, version)
);
