-- Auth (docs/messages-auth.md): accounts, handles, sign-in methods,
-- sessions, challenges, invites, tombstones, the Apple revocation outbox,
-- the deletion list and the job runner's bookkeeping.

-- The one-row account counter (auth §6.6, lock 1) and service settings
-- (lock 2). The gate is on by default in every environment.
CREATE TABLE account_counter (
    one boolean PRIMARY KEY DEFAULT true CHECK (one),
    n   integer NOT NULL CHECK (n >= 0)
);
INSERT INTO account_counter (n) VALUES (0);

CREATE TABLE settings (
    one          boolean PRIMARY KEY DEFAULT true CHECK (one),
    invite_gate  boolean NOT NULL DEFAULT true,
    away_until   timestamptz,
    max_accounts integer NOT NULL DEFAULT 200
);
INSERT INTO settings DEFAULT VALUES;

-- Member numbers start at 1 and are never reused (auth §6.1).
CREATE SEQUENCE member_number_seq START 1;

CREATE TABLE accounts (
    id                uuid PRIMARY KEY,
    member_number     bigint NOT NULL UNIQUE DEFAULT nextval('member_number_seq'),
    created_at        timestamptz NOT NULL,
    state             text NOT NULL CHECK (state IN ('pending_handle', 'active')),
    handle            text,
    webauthn_user_id  bytea NOT NULL UNIQUE,
    invited_by        uuid,
    handle_changed_at timestamptz,
    -- Incremented by every method removal, Apple consent-revoked or
    -- account-delete, and ban (auth §5.5).
    auth_version      integer NOT NULL DEFAULT 0,
    -- Moderation's columns (moderation 7.1).
    banned_at         timestamptz,
    ban_rule          integer,
    invite_hold       boolean NOT NULL DEFAULT false,
    CHECK ((state = 'pending_handle') = (handle IS NULL))
);
CREATE INDEX accounts_pending ON accounts (created_at) WHERE state = 'pending_handle';
CREATE INDEX accounts_invited_by ON accounts (invited_by) WHERE invited_by IS NOT NULL;

-- One table for active and held handles, so one unique index settles every
-- race (auth §6.4 rule 8, §6.5).
CREATE TABLE handles (
    handle     text PRIMARY KEY,
    account_id uuid,               -- NULL: held with no account link (deleted)
    active     boolean NOT NULL,   -- the account's current handle
    held_until timestamptz,        -- not active: free after this; NULL: for good
    CHECK (NOT active OR account_id IS NOT NULL)
);
CREATE UNIQUE INDEX handles_one_active ON handles (account_id) WHERE active;
CREATE INDEX handles_held ON handles (held_until) WHERE NOT active;

-- An Apple identity is (environment, sub); each environment has its own
-- database, so sub alone is unique here (auth §4.3).
CREATE TABLE apple_identities (
    account_id    uuid PRIMARY KEY REFERENCES accounts (id),
    sub           text NOT NULL UNIQUE,
    client_id     text NOT NULL,
    refresh_token text,
    authorized_at timestamptz NOT NULL,
    created_at    timestamptz NOT NULL
);

CREATE TABLE passkeys (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    credential_id bytea NOT NULL UNIQUE,
    account_id    uuid NOT NULL REFERENCES accounts (id),
    cose_key      bytea NOT NULL,
    sign_count    bigint NOT NULL,
    be            boolean NOT NULL,
    bs            boolean NOT NULL,
    fmt           text NOT NULL,
    created_at    timestamptz NOT NULL,
    last_used_at  timestamptz
);
CREATE INDEX passkeys_account ON passkeys (account_id);

CREATE TABLE sessions (
    id             uuid PRIMARY KEY,
    token_hash     bytea NOT NULL UNIQUE,   -- SHA-256 of the 32 token bytes
    account_id     uuid NOT NULL REFERENCES accounts (id),
    device_id      uuid UNIQUE,             -- NULL: unbound
    auth_method    text NOT NULL,           -- 'apple' or 'passkey:<row id>'
    created_at     timestamptz NOT NULL,
    last_seen_at   timestamptz NOT NULL,
    expires_at     timestamptz NOT NULL,
    reauth_at      timestamptz,
    reauth_version integer
);
CREATE INDEX sessions_account ON sessions (account_id);
CREATE INDEX sessions_expires ON sessions (expires_at);

-- Apple nonces (id = the nonce's hash) and passkey challenges (id = the
-- 16-byte challenge id). Claimed by DELETE … RETURNING.
CREATE TABLE auth_challenges (
    id           bytea PRIMARY KEY,
    hash         bytea NOT NULL,
    kind         text NOT NULL CHECK (kind IN ('apple', 'passkey_get', 'passkey_create')),
    purpose      text NOT NULL,
    session_id   uuid,
    user_id      bytea,
    auth_version integer,
    address_key  bytea NOT NULL,
    created_at   timestamptz NOT NULL,
    expires_at   timestamptz NOT NULL
);
CREATE INDEX auth_challenges_address ON auth_challenges (address_key, created_at);
CREATE INDEX auth_challenges_expires ON auth_challenges (expires_at);
CREATE INDEX auth_challenges_session ON auth_challenges (session_id) WHERE session_id IS NOT NULL;

CREATE TABLE signup_tickets (
    hash       bytea PRIMARY KEY,
    aud        text NOT NULL,
    sub        text NOT NULL,
    iat        timestamptz NOT NULL,
    nonce      text NOT NULL,
    code       text NOT NULL,
    expires_at timestamptz NOT NULL
);
CREATE INDEX signup_tickets_sub ON signup_tickets (sub);
CREATE INDEX signup_tickets_expires ON signup_tickets (expires_at);

CREATE TABLE invites (
    id                 bytea PRIMARY KEY,
    code_hash          bytea NOT NULL UNIQUE,
    inviter            uuid,                 -- NULL: minted by the owner
    created_at         timestamptz NOT NULL,
    expires_at         timestamptz NOT NULL,
    used_at            timestamptz,
    used_by            uuid,
    revoked_at         timestamptz,
    reserved_until     timestamptz,
    reserved_challenge bytea
);
CREATE INDEX invites_inviter ON invites (inviter) WHERE inviter IS NOT NULL;
CREATE INDEX invites_reserved ON invites (reserved_challenge) WHERE reserved_challenge IS NOT NULL;

-- Ban tombstones: keyed hashes of an Apple subject or a credential id
-- (auth §6.3). Moderation writes them; auth reads them.
CREATE TABLE tombstones (
    tag        bytea PRIMARY KEY,
    account_id uuid NOT NULL,
    created_at timestamptz NOT NULL
);

-- The Apple revocation outbox (auth §4.5).
CREATE TABLE apple_revocations (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sub        text NOT NULL,
    client_id  text NOT NULL,
    token      text NOT NULL,
    state      text NOT NULL CHECK (state IN ('held', 'due')),
    due_at     timestamptz NOT NULL,
    attempts   integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL
);
CREATE INDEX apple_revocations_due ON apple_revocations (due_at);
CREATE INDEX apple_revocations_sub ON apple_revocations (sub);

CREATE TABLE apple_notice_ids (
    jti     text PRIMARY KEY,
    seen_at timestamptz NOT NULL
);

-- Operations 5.1: one row per deleted account, kept 35 days.
CREATE TABLE deletion_list (
    account_id  uuid PRIMARY KEY,
    deleted_at  timestamptz NOT NULL,
    notified_at timestamptz,
    token_hash  bytea
);
CREATE INDEX deletion_list_token ON deletion_list (token_hash) WHERE token_hash IS NOT NULL;
CREATE INDEX deletion_list_unnotified ON deletion_list (deleted_at) WHERE notified_at IS NULL;

-- Operations 5.4: the job runner's bookkeeping.
CREATE TABLE job_runs (
    name       text PRIMARY KEY,
    last_ok_at timestamptz,
    last_run_at timestamptz,
    last_error text
);
