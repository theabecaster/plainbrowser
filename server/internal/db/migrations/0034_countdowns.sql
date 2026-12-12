-- Countdowns, tier B (docs/research/chat-timer-plan.md §5.3, §14.7, §14.8 R13, R15): the
-- Live Activity a countdown message starts on its recipients' Lock Screens, by push.
--
-- NUMBER 0034, assigned by the lead (2026-12-09): 0031 is new-device-journey, 0032 and 0033
-- are mod-notices. Migrations must be contiguous (db.LoadMigrations), so on its own branch
-- (whose last migration is 0030) the server refuses to start: this lands only after 0031 to
-- 0033 are merged below it. Its tests ran as 0031 on the branch. It depends on nothing added
-- after 0030; renumber again at merge if those numbers moved.
-- 2026-12-11 (lead): it becomes 0037, after mod-write-json 0033 and 0034, new-device-journey
-- 0035 and reset-extra 0036. The file is renamed when those are on dev; the final number is set
-- at merge time.
--
-- Additive only: the old build never reads these columns or tables. During the deploy overlap
-- the old build's bundles carry no countdown and its Delete Account leaves no row here that
-- names the account for longer than the 8-hour sweep (no table here references accounts).

SET LOCAL lock_timeout = '3s';

-- The push-to-start token (hex) of a device's Live Activities, sent by the app with
-- PUT /v1/devices/me/push. It follows the device's push_environment and goes whenever the
-- push token goes (sign-out, removal, DELETE push, an APNs 410 on the alert token).
ALTER TABLE devices ADD COLUMN activity_token text;
ALTER TABLE devices ADD COLUMN activity_token_at timestamptz;
CREATE INDEX devices_activity_token ON devices (activity_token) WHERE activity_token IS NOT NULL;

-- What POST /v1/bundles answered about a countdown member ('accepted', 'skipped'), so a
-- duplicate answers the same. NULL: the bundle carried none, or the sweep cleared it 8 h after
-- the accept (the 8-hour retention covers this marker too).
ALTER TABLE sent_bundles ADD COLUMN countdown text;
CREATE INDEX sent_bundles_countdown ON sent_bundles (accepted_at) WHERE countdown IS NOT NULL;

-- One row per countdown the server accepted. Deleted at expires_at (the start + 8 h) by the
-- sweep, and at once when its sender's account is deleted.
CREATE TABLE countdowns (
    key             text PRIMARY KEY,         -- the countdownKey (§5.1), base64url of 16 bytes
    conversation_id uuid NOT NULL,
    sender          uuid NOT NULL,            -- the sender's account
    seq             bigint NOT NULL,          -- the countdown message's seq
    at              timestamptz NOT NULL,     -- the countdown message's accepted time
    duration_s      integer NOT NULL CHECK (duration_s BETWEEN 60 AND 14400),
    extensions      smallint NOT NULL DEFAULT 0 CHECK (extensions BETWEEN 0 AND 3),
    ends_at         timestamptz NOT NULL,     -- at + duration_s + 300 s per extension
    state           text NOT NULL DEFAULT 'running'
                    CHECK (state IN ('running', 'cancelled', 'replaced', 'unsent', 'ended')),
    pushes          integer NOT NULL DEFAULT 0, -- APNs requests made for it (cost guard)
    expires_at      timestamptz NOT NULL      -- at + 8 h
);
CREATE INDEX countdowns_sender ON countdowns (sender, conversation_id, seq);
CREATE INDEX countdowns_expires ON countdowns (expires_at);

-- The devices a countdown's push-to-start goes to, picked in the accepting transaction.
CREATE TABLE countdown_targets (
    key        text NOT NULL REFERENCES countdowns (key) ON DELETE CASCADE,
    device_id  uuid NOT NULL,
    created_at timestamptz NOT NULL,
    sent_at    timestamptz,
    outcome    text,                          -- sent, token_gone, rejected, failed, no_token, ineligible
    PRIMARY KEY (key, device_id)
);
CREATE INDEX countdown_targets_device ON countdown_targets (device_id, created_at);

-- The starts each sender made, for the rolling hour and day quotas (rows live 24 h; the
-- conversation is cleared after the hour its cap needs). started: the start got a row (it
-- counts toward the daily cap); false: logged for the per-chat cap only.
CREATE TABLE countdown_starts (
    sender          uuid NOT NULL,
    conversation_id uuid,
    at              timestamptz NOT NULL,
    started         boolean NOT NULL
);
CREATE INDEX countdown_starts_sender ON countdown_starts (sender, at);

-- Push-to-starts per recipient device, for its hourly cap (rows live 1 h). Kept apart from
-- countdown_targets so a sender's deletion never refunds a recipient's cap; nothing here
-- names a sender or a countdown.
CREATE TABLE countdown_device_starts (
    device_id uuid NOT NULL,
    at        timestamptz NOT NULL
);
CREATE INDEX countdown_device_starts_device ON countdown_device_starts (device_id, at);

-- One APNs broadcast channel per countdown and push environment actually used. key is NULL
-- once its countdown is gone (account deletion, the sweep): the row then lives only until
-- the channel is ended and deleted at APNs. channel_id NULL: a creation in flight (the
-- intent is stored before APNs is asked, so two workers never both create one).
CREATE TABLE countdown_channels (
    id          bigserial PRIMARY KEY,
    key         text REFERENCES countdowns (key) ON DELETE SET NULL,
    environment text NOT NULL CHECK (environment IN ('sandbox', 'production')),
    channel_id  text,                         -- apns-channel-id, as APNs gave it
    created_at  timestamptz NOT NULL,
    expires_at  timestamptz NOT NULL,         -- the countdown's expires_at: deleted after it
    ended_at    timestamptz                   -- the end push went
);
CREATE UNIQUE INDEX countdown_channels_key ON countdown_channels (key, environment) WHERE key IS NOT NULL;
CREATE INDEX countdown_channels_expires ON countdown_channels (expires_at);

-- The work: start (push-to-start per target), update (+5 on the channels), zero (the "z": 1
-- update at the end), end (the end push, 15 min after zero, or at once after a cancel,
-- replacement or unsend) and purge (end and delete one channel whose countdown is gone).
CREATE TABLE countdown_jobs (
    id         bigserial PRIMARY KEY,
    key        text REFERENCES countdowns (key) ON DELETE CASCADE,
    channel    bigint REFERENCES countdown_channels (id) ON DELETE CASCADE,
    kind       text NOT NULL CHECK (kind IN ('start', 'update', 'zero', 'end', 'purge')),
    due_at     timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,          -- retried until then, never after
    attempts   integer NOT NULL DEFAULT 0,
    claimed_at timestamptz,
    claim      bigint,                        -- the claimant's random fence
    done_at    timestamptz,
    outcome    text,
    CHECK ((kind = 'purge') = (channel IS NOT NULL))
);
CREATE INDEX countdown_jobs_due ON countdown_jobs (due_at) WHERE done_at IS NULL;
CREATE INDEX countdown_jobs_key ON countdown_jobs (key, kind) WHERE done_at IS NULL;
CREATE UNIQUE INDEX countdown_jobs_one_timer ON countdown_jobs (key, kind) WHERE done_at IS NULL AND kind IN ('zero', 'end', 'start');
CREATE INDEX countdown_jobs_done ON countdown_jobs (done_at) WHERE done_at IS NOT NULL;

-- The cost guard's counter (operations status): per UTC day, the countdowns started, the
-- push-to-start pushes, the channel pushes, the channel management calls and the starts
-- skipped by a quota or the breaker.
CREATE TABLE countdown_usage (
    day            date PRIMARY KEY,
    starts         integer NOT NULL DEFAULT 0,
    start_pushes   integer NOT NULL DEFAULT 0,
    channel_pushes integer NOT NULL DEFAULT 0,
    channel_calls  integer NOT NULL DEFAULT 0,
    skipped        integer NOT NULL DEFAULT 0
);
