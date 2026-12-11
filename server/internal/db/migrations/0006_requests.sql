-- Requests, blocks, read positions and unread counts
-- (docs/messages-api.md §7, §8).

-- accepted(a, b): account a accepted account b (wire §8).
CREATE TABLE accepted (
    a  uuid NOT NULL,
    b  uuid NOT NULL,
    at timestamptz NOT NULL,
    PRIMARY KEY (a, b)
);
CREATE INDEX accepted_b ON accepted (b);

CREATE TABLE blocks (
    blocker uuid NOT NULL,
    blocked uuid NOT NULL,
    at      timestamptz NOT NULL,
    PRIMARY KEY (blocker, blocked)
);
CREATE INDEX blocks_blocked ON blocks (blocked);

-- A member's request: the DM request generation (raised when a new request
-- starts; DMs only) and the account whose message or add made it one.
ALTER TABLE conversation_members
    ADD COLUMN generation   bigint,
    ADD COLUMN requested_by uuid;
CREATE INDEX conversation_members_requests ON conversation_members (account_id) WHERE state = 'request';

-- The one message bundle a sender may have in a DM request, per generation.
CREATE TABLE request_messages (
    conversation_id uuid NOT NULL REFERENCES conversations (id),
    sender          uuid NOT NULL,
    generation      bigint NOT NULL,
    seq             bigint NOT NULL,
    PRIMARY KEY (conversation_id, sender, generation)
);

-- Read positions: per device, and the account's monotonic maximum.
CREATE TABLE device_reads (
    device_id       uuid NOT NULL,
    conversation_id uuid NOT NULL,
    seq             bigint NOT NULL,
    PRIMARY KEY (device_id, conversation_id)
);
CREATE TABLE account_reads (
    account_id      uuid NOT NULL,
    conversation_id uuid NOT NULL,
    seq             bigint NOT NULL,
    PRIMARY KEY (account_id, conversation_id)
);

-- One counting row per recipient account per counted message (wire §7).
CREATE TABLE unread_items (
    account_id      uuid NOT NULL,
    conversation_id uuid NOT NULL,
    seq             bigint NOT NULL,
    ping            boolean NOT NULL,
    sender          uuid NOT NULL,
    at              timestamptz NOT NULL,
    PRIMARY KEY (account_id, conversation_id, seq)
);
CREATE INDEX unread_items_at ON unread_items (at);
CREATE INDEX unread_items_seq ON unread_items (conversation_id, seq);

-- The 15-second "this conversation is on screen" signal of a device.
CREATE TABLE visible (
    account_id      uuid NOT NULL,
    conversation_id uuid NOT NULL,
    device_id       uuid NOT NULL,
    expires_at      timestamptz NOT NULL,
    PRIMARY KEY (account_id, conversation_id, device_id)
);
CREATE INDEX visible_expires ON visible (expires_at);
