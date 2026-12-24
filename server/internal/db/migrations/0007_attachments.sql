-- Attachments (docs/messages-api.md §9, docs/messages-operations.md §8).

CREATE TABLE attachments (
    id               uuid PRIMARY KEY,
    account_id       uuid,                  -- the reserver; NULL once its account is deleted
    device_id        uuid NOT NULL,
    conversation_id  uuid NOT NULL,
    kind             text NOT NULL CHECK (kind IN ('image', 'video', 'card_image')),
    size             bigint NOT NULL,
    sha256           bytea NOT NULL,
    staging_key      text NOT NULL UNIQUE,  -- random, single use; the final key is final/<id>
    state            text NOT NULL CHECK (state IN ('reserved', 'finalizing', 'final', 'failed')),
    attempt          uuid,                  -- fences one finalize attempt
    attempt_at       timestamptz,
    reserved_at      timestamptz NOT NULL,
    counted          boolean NOT NULL DEFAULT true,  -- still in its upload counter
    finalized_at     timestamptz,           -- set once
    expires_at       timestamptz,
    failed_at        timestamptz,
    staging_gone_at  timestamptz,
    objects_gone_at  timestamptz
);
CREATE INDEX attachments_open ON attachments (reserved_at) WHERE state IN ('reserved', 'finalizing');
CREATE INDEX attachments_final ON attachments (finalized_at) WHERE state = 'final';
CREATE INDEX attachments_failed ON attachments (failed_at) WHERE state = 'failed';
CREATE INDEX attachments_account ON attachments (account_id);

-- The day quota: bytes and reservations per account per UTC day, counted
-- at reserve.
CREATE TABLE upload_counters (
    account_id uuid NOT NULL,
    day        date NOT NULL,
    bytes      bigint NOT NULL,
    n          integer NOT NULL,
    PRIMARY KEY (account_id, day)
);

-- When a member left, for downloads: a removed member keeps what was
-- shared before its removal.
ALTER TABLE former_members ADD COLUMN removed_at timestamptz;
