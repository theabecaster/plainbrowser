-- Email sign-in (docs/messages-auth.md §4A; owner, 2026-12-05): a 6-digit
-- code sent to an address signs in, or creates the account. The address
-- is stored normalized (trimmed, lowercase) and only to sign in; the code
-- only as an HMAC under the rate key.

-- One address per account, one account per address.
CREATE TABLE email_identities (
    account_id  uuid PRIMARY KEY REFERENCES accounts (id),
    email       text NOT NULL UNIQUE,
    created_at  timestamptz NOT NULL,
    verified_at timestamptz NOT NULL
);

-- The one live code of an address. A new code replaces the last one.
CREATE TABLE email_codes (
    email      text PRIMARY KEY,
    code_hash  bytea NOT NULL,
    purpose    text NOT NULL CHECK (purpose IN ('sign_in', 'reauth')),
    session_id uuid,
    attempts   integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL
);
CREATE INDEX email_codes_expires ON email_codes (expires_at);
