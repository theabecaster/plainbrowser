-- Production readiness (docs/research/messages-review-2026-12-05.md, package 1).

-- M21: an address holds one live code per purpose, so a sign-in someone
-- else starts never replaces the code a signed-in user asked for to
-- confirm Delete Account. A new table, not a new key on email_codes: the
-- build still serving during a deploy keeps writing email_codes with its
-- ON CONFLICT (email), and must keep working until the new one takes over.
-- email_codes is dropped by a later migration, once no build uses it.
CREATE TABLE email_purpose_codes (
    email      text NOT NULL,
    purpose    text NOT NULL CHECK (purpose IN ('sign_in', 'reauth')),
    code_hash  bytea NOT NULL,
    session_id uuid,
    attempts   integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (email, purpose)
);
CREATE INDEX email_purpose_codes_expires ON email_purpose_codes (expires_at);

-- The global storage budget (wire §9): the bytes the bucket holds are the
-- sizes of rows whose objects are not gone yet.
CREATE INDEX attachments_stored ON attachments (size) WHERE objects_gone_at IS NULL;
