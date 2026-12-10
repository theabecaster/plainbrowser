-- Site claims, phase 1 (docs/research/site-claim-design.md §5.1, §9).
-- PROVISIONAL NUMBER: the lead renumbers this migration at merge (other
-- lanes hold 0031 to 0036+), and deletes the placeholder files before it.

-- The switch (§7): off until plain-server claims mode staff|on.
ALTER TABLE settings ADD COLUMN claims_mode text NOT NULL DEFAULT 'off'
    CHECK (claims_mode IN ('off', 'staff', 'on'));
-- The "New site claim" push to Plain's owner: 1 an hour (L20).
ALTER TABLE settings ADD COLUMN claims_push_at timestamptz;

-- No foreign key to accounts, as the comment tables (0011): Delete
-- Account and the ban rewrite the rows themselves.
CREATE TABLE site_claims (
    id              uuid PRIMARY KEY,
    host            text NOT NULL,
    account_id      uuid,
    record_value    text,
    state           text NOT NULL CHECK (state IN ('pending', 'waiting', 'active', 'paused', 'ended')),
    end_reason      text CHECK (end_reason IN ('released', 'expired', 'lapsed', 'replaced', 'revoked',
                                               'denied', 'account_deleted', 'banned')),
    problem         text,
    created_at      timestamptz NOT NULL,
    expires_at      timestamptz,
    active_at       timestamptz,
    confirmed_until timestamptz,
    effects_until   timestamptz,
    replace_after   timestamptz,
    looked_at       timestamptz,
    ended_at        timestamptz,
    CHECK ((state = 'ended') = (end_reason IS NOT NULL)),
    CHECK (state = 'ended' OR (account_id IS NOT NULL AND record_value IS NOT NULL))
);
CREATE UNIQUE INDEX site_claims_holder ON site_claims (host) WHERE state IN ('active', 'paused');
CREATE UNIQUE INDEX site_claims_open   ON site_claims (host, account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_account ON site_claims (account_id) WHERE state <> 'ended';
CREATE INDEX site_claims_value   ON site_claims (host, record_value) WHERE state <> 'ended';
CREATE INDEX site_claims_expiry  ON site_claims (expires_at) WHERE state IN ('pending', 'waiting');
CREATE INDEX site_claims_effects ON site_claims (effects_until) WHERE state IN ('active', 'paused');
CREATE INDEX site_claims_ended   ON site_claims (ended_at) WHERE state = 'ended';

-- One row per host with a live claim: its schedule and its lease.
CREATE TABLE site_claim_hosts (
    host         text PRIMARY KEY,
    next_check   timestamptz NOT NULL,
    held_until   timestamptz,
    leased_until timestamptz,
    lease_seq    bigint NOT NULL DEFAULT 0,
    checked_at   timestamptz,
    retry_day    date,
    retries      integer NOT NULL DEFAULT 0
);
CREATE INDEX site_claim_hosts_due ON site_claim_hosts (next_check);

CREATE TABLE site_claim_log (
    id        bigserial PRIMARY KEY,
    at        timestamptz NOT NULL,
    claim_id  uuid NOT NULL,
    host      text NOT NULL,
    actor     uuid,
    action    text NOT NULL,
    detail    text
);
CREATE INDEX site_claim_log_host  ON site_claim_log (host, id);
CREATE INDEX site_claim_log_at    ON site_claim_log (at);
CREATE INDEX site_claim_log_claim ON site_claim_log (claim_id);
CREATE INDEX site_claim_log_actor ON site_claim_log (actor) WHERE actor IS NOT NULL;

-- Plain's denied list (§2.7). account_id null: nobody may claim the host
-- (and, unless exact, any host under it). Set: that account may not.
CREATE TABLE site_claim_denied (
    host        text NOT NULL,
    account_id  uuid,
    exact       boolean NOT NULL DEFAULT false,
    note        text,
    at          timestamptz NOT NULL
);
CREATE UNIQUE INDEX site_claim_denied_key ON site_claim_denied
    (host, coalesce(account_id, '00000000-0000-0000-0000-000000000000'));

-- Hosting names the Public Suffix List lacks, where users cannot write DNS
-- for their subdomain, and shared dynamic DNS services (§2.1).
INSERT INTO site_claim_denied (host, note, at)
SELECT h, 'seed: user-content host or shared DNS (design §2.1)', '2026-12-10T00:00:00Z'
FROM unnest(ARRAY['substack.com', 'medium.com', 'wordpress.com', 'tumblr.com', 'squarespace.com',
                  'weebly.com', 'neocities.org', 'glitch.me', 'afraid.org', 'mooo.com']) AS h;
