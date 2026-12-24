-- Commits and bundles (docs/messages-api.md §5).

-- The companion bundle of an applied commit, for the commit's idempotency:
-- a repeat with the same commit and companion answers its first result.
ALTER TABLE commits
    ADD COLUMN companion_hash bytea,    -- the companion bundle's hash, or null
    ADD COLUMN bundle_seq     bigint;   -- its seq, or null

-- Each member's own state in the conversation (wire §8) and its mute.
ALTER TABLE conversation_members
    ADD COLUMN state       text NOT NULL DEFAULT 'accepted' CHECK (state IN ('accepted', 'request', 'deleted')),
    ADD COLUMN muted_until bigint;

-- The dedup key of every accepted bundle: (account, device, client_id),
-- kept 37 days. It also answers "a message of this conversation sent by
-- this account" for retract_seq.
CREATE TABLE sent_bundles (
    account_id      uuid NOT NULL,
    device_id       uuid NOT NULL,
    client_id       uuid NOT NULL,
    hash            bytea NOT NULL,
    conversation_id uuid NOT NULL,
    seq             bigint NOT NULL,
    class           smallint NOT NULL,
    accepted_at     timestamptz NOT NULL,
    PRIMARY KEY (account_id, device_id, client_id)
);
CREATE INDEX sent_bundles_accepted ON sent_bundles (accepted_at);
CREATE INDEX sent_bundles_seq ON sent_bundles (conversation_id, seq);

-- An account a commit removed, or that left: it may read the commit chain
-- through the commit that took it out.
CREATE TABLE former_members (
    conversation_id uuid NOT NULL REFERENCES conversations (id),
    account_id      uuid NOT NULL,
    through_version bigint NOT NULL,
    PRIMARY KEY (conversation_id, account_id)
);
