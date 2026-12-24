-- Account data follows the account (docs/messages-account-data.md; wire §4B, §4C; protocol §9B,
-- §9C). Both are sealed on the phone under keys only the account key derives; the server never
-- opens them. Both go with the account (operations 5.1, devices.DeleteAccountData).

-- The account's settings: one sealed record, ordered by revision like the profile (§4A).
CREATE TABLE account_settings (
    account_id uuid PRIMARY KEY REFERENCES accounts (id),
    revision   bigint NOT NULL CHECK (revision > 0),
    blob       bytea NOT NULL CHECK (octet_length(blob) BETWEEN 45 AND 65536),
    updated_at timestamptz NOT NULL
);

-- The history log: per account, records numbered by pos from 1. head is the last pos given,
-- floor the highest pos trimmed by the size cap, bytes the sum of the stored blobs, forgotten
-- the number of forgotten ids (capped: they cost rows without storing history).
CREATE TABLE history_logs (
    account_id uuid PRIMARY KEY REFERENCES accounts (id),
    head       bigint NOT NULL DEFAULT 0,
    floor      bigint NOT NULL DEFAULT 0,
    bytes      bigint NOT NULL DEFAULT 0,
    forgotten  bigint NOT NULL DEFAULT 0
);

CREATE TABLE history_records (
    account_id uuid NOT NULL REFERENCES accounts (id),
    pos        bigint NOT NULL,
    record_id  bytea NOT NULL CHECK (octet_length(record_id) = 16),
    blob       bytea NOT NULL CHECK (octet_length(blob) BETWEEN 45 AND 32829),
    PRIMARY KEY (account_id, pos)
);
CREATE UNIQUE INDEX history_records_on_id ON history_records (account_id, record_id);

-- Ids an unsend or a deletion took back: never stored again, whoever uploads them late.
CREATE TABLE history_forgotten (
    account_id uuid NOT NULL REFERENCES accounts (id),
    record_id  bytea NOT NULL CHECK (octet_length(record_id) = 16),
    PRIMARY KEY (account_id, record_id)
);
