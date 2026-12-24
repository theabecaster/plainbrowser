-- The account's own profile (docs/messages-api.md §4A, docs/messages-protocol.md §9A): one
-- sealed blob per account, opaque to the server. The name and photo inside are sealed under a
-- key only the account key derives. revision orders writes (compare-and-set on base); the row
-- goes with the account (auth §8 step 3).
CREATE TABLE account_profiles (
    account_id uuid PRIMARY KEY REFERENCES accounts (id),
    revision   bigint NOT NULL CHECK (revision > 0),
    blob       bytea NOT NULL CHECK (octet_length(blob) BETWEEN 45 AND 163840),
    updated_at timestamptz NOT NULL
);
