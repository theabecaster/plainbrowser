-- Push jobs (docs/messages-api.md §13, docs/research/messages-notifications.md §5).

-- One notification job per recipient row whose precedence allows a push,
-- inserted in the accepting transaction, so it is durable across crashes.
CREATE TABLE push_jobs (
    id              bigserial PRIMARY KEY,
    device_id       uuid NOT NULL,
    account_id      uuid NOT NULL,
    conversation_id uuid,                  -- NULL: the owner push (moderation 6.1)
    kind            text NOT NULL CHECK (kind IN ('m', 'p', 'c', 'x', 'o')),
    seq             bigint NOT NULL,       -- the seq the row shows; for x the retracted seq
    q               bigint,                -- the device's queue number of the envelope
    sender          uuid,
    quiet           boolean NOT NULL DEFAULT false,  -- a reaction: passive, never a sound
    body            text,                  -- the owner push's alert body
    created_at      timestamptz NOT NULL,
    due_at          timestamptz NOT NULL,
    attempts        integer NOT NULL DEFAULT 0,
    claimed_at      timestamptz,
    done_at         timestamptz,
    outcome         text
);
CREATE INDEX push_jobs_due ON push_jobs (due_at) WHERE done_at IS NULL;
CREATE INDEX push_jobs_device ON push_jobs (device_id, conversation_id) WHERE done_at IS NULL;
CREATE INDEX push_jobs_done ON push_jobs (done_at) WHERE done_at IS NOT NULL;
CREATE INDEX push_jobs_account ON push_jobs (account_id);

-- The interruption reservation of each row on each device: the last seq
-- that sounded and when. Written in the job's transaction before sending,
-- so a lost APNs answer or a worker crash can never sound twice.
CREATE TABLE push_rows (
    device_id       uuid NOT NULL,
    conversation_id uuid NOT NULL,
    row             text NOT NULL CHECK (row IN ('m', 'p')),
    seq             bigint NOT NULL,
    at              timestamptz NOT NULL,
    PRIMARY KEY (device_id, conversation_id, row)
);

-- A busy group: 20 or more counted messages in the trailing 10 minutes;
-- it ends below 5 in 10 minutes.
ALTER TABLE conversations ADD COLUMN busy boolean NOT NULL DEFAULT false;
-- counted: the bundle is a message that counts (notify normal or ping to
-- someone); reactions and silent messages are not "counted messages".
ALTER TABLE sent_bundles ADD COLUMN counted boolean NOT NULL DEFAULT false;
CREATE INDEX sent_bundles_recent ON sent_bundles (conversation_id, accepted_at) WHERE counted;
