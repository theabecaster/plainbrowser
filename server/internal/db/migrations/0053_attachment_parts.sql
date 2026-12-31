-- Uploads that arrive in parts (docs/messages-api.md §9 "Parts"). A row with parts_unit set is one;
-- every other row, and every row an older build writes, leaves the new columns at their defaults.
-- The bytes lie in the bucket under parts/; here are only the ranges that arrived, each with the
-- SHA-256 of its encrypted bytes, so a repeat is told from another part.
--
-- Additive only: no new value of attachments.state, and the parts of a row go with it, so the
-- older build's jobs and its Delete Account work on these rows during the overlap.

SET LOCAL lock_timeout = '3s';

ALTER TABLE attachments
    ADD COLUMN parts_unit    integer,                    -- parts start on it; NULL: a direct upload
    ADD COLUMN parts_bytes   bigint NOT NULL DEFAULT 0,  -- stored so far; size: whole
    ADD COLUMN last_part_at  timestamptz,
    ADD COLUMN ends_at       timestamptz,                -- no part is taken after it
    ADD COLUMN parts_gone_at timestamptz;                -- nothing is left under its parts/ prefix

-- The uploads whose parts may still lie in the bucket.
CREATE INDEX attachments_parts_held ON attachments (reserved_at) WHERE parts_unit IS NOT NULL AND parts_gone_at IS NULL;

CREATE TABLE attachment_parts (
    attachment_id uuid NOT NULL REFERENCES attachments (id) ON DELETE CASCADE,
    start         bigint NOT NULL,
    length        integer NOT NULL,
    sha256        bytea NOT NULL,
    claim         uuid NOT NULL,         -- the request that writes it
    claimed_at    timestamptz NOT NULL,
    stored_at     timestamptz,           -- NULL: claimed, not known to be in the bucket
    PRIMARY KEY (attachment_id, start)
);
