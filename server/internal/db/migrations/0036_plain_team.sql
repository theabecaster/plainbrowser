-- Plain Team, everyone's first friend (docs/research/team-friend-design.md §7, §8.4, §8.6, §18).
-- New tables only: the old build never reads them, so the deploy overlap is safe.

-- One welcome per account, ever. Made pending in the transaction of the account's first identity
-- publish (or by `plain-server team backfill`), with a team_greet row queued to Plain Team's
-- devices. Done once the server stores a message bundle from Plain Team in their DM, or one from
-- the person (they wrote first: the bot answers instead); expired once its 3 tries are spent; cancelled
-- by a ban, a block either way or Delete Account, each in its own transaction, which also voids
-- its queued team_greet rows; a block before any greeting leaves a cancelled row (source
-- 'block'). A row of any state means "never again": no second greeting after Start Fresh, a new
-- device, an unblock or a backfill.
CREATE TABLE team_greetings (
    account_id   uuid PRIMARY KEY,
    state        text NOT NULL CHECK (state IN ('pending', 'done', 'cancelled', 'expired')),
    source       text NOT NULL CHECK (source IN ('identity', 'backfill', 'block')),
    tries        integer NOT NULL DEFAULT 0,  -- re-enqueues after the first row: at most 3
    created_at   timestamptz NOT NULL,
    enqueued_at  timestamptz NOT NULL,        -- the last team_greet row queued
    done_at      timestamptz,
    cancelled_at timestamptz
);
CREATE INDEX team_greetings_pending ON team_greetings (enqueued_at) WHERE state = 'pending';
CREATE INDEX team_greetings_backfill ON team_greetings (created_at) WHERE source = 'backfill';

-- The DMs in which Plain Team has sent a message bundle: the first one is not pushed (§7.1.5).
-- Kept for the conversation's life, unlike sent_bundles (37 days).
CREATE TABLE team_dms (
    conversation_id uuid PRIMARY KEY,
    first_at        timestamptz NOT NULL
);

-- One row: the kill switch the app reads from GET /v1/account/status (§8.6), and the watchdog's
-- state (§8.4).
CREATE TABLE team_state (
    one           boolean PRIMARY KEY DEFAULT true CHECK (one),
    assist        text NOT NULL DEFAULT 'articles' CHECK (assist IN ('on', 'articles')),
    -- The cloud provider the consent card names; set with "on", never "on" without one.
    provider      text CHECK (provider IN ('openai', 'anthropic', 'gemini')),
    failing_since timestamptz,              -- the first watchdog run of the current failure
    problems      text[] NOT NULL DEFAULT '{}',
    alerted_at    timestamptz,              -- the failure's one email went; the clear mail is owed
    -- The watchdog's mail being sent: stored with its place in the alert budget before the first
    -- try, so every retry sends the same bytes under the same key and spends no second place.
    mail_kind     text CHECK (mail_kind IN ('alert', 'clear')),
    mail_to       text,
    mail_subject  text,
    mail_text     text,
    mail_key      text,
    CHECK (assist = 'articles' OR provider IS NOT NULL)
);
INSERT INTO team_state DEFAULT VALUES;
