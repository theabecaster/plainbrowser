-- Moderation notices and appeals (docs/research/mod-notices-design.md §6, §9).
-- Independent of new-device-journey's migration: whichever lands second
-- takes the next free numbers (the loader refuses a gap).
-- One event per restriction of a person's comment or account, the person's
-- appeals, the reports a decision rests on, and the notices still to send.
-- Additive only: new tables, no foreign key to a table
-- the previous build writes, so its Delete Account and its moderation
-- commands keep working during the deploy overlap. What they do then
-- without an event is repaired by the daily expire_mod_events job (and by
-- `plain-server notices backfill`, safe to run at any time).

-- Nothing here alters an existing table, so no ACCESS EXCLUSIVE lock is
-- taken on one (the id triggers below take SHARE ROW EXCLUSIVE on comments,
-- comment_reports and reports, which waits for writes but not for reads); the backfill writes only report rows' hold_released_at
-- (row locks) and locks the held and removed comments' rows while it
-- reads them. The reports' revision and the count of lifted comment
-- restrictions are 0031, before it, in their own short transaction. The cap is kept as in 0030: past 3 seconds of waiting this
-- migration rolls back and db.Migrate tries again.
SET LOCAL lock_timeout = '3s';

CREATE TABLE mod_events (
    id            uuid PRIMARY KEY,
    account_id    uuid NOT NULL,                 -- the affected account (the reporter for kind report)
    kind          text NOT NULL CHECK (kind IN ('comment', 'ban', 'report')),
    phase         text CHECK (phase IN ('hidden', 'removed')),
    rule          integer,                       -- NULL for a hidden comment and a report entry
    auto          boolean NOT NULL DEFAULT false, -- the automatic hold
    basis         text CHECK (basis IN ('comments', 'messages', 'account')),
    at            timestamptz NOT NULL,          -- when the restriction began; never reset
    silent        boolean NOT NULL DEFAULT false,
    silent_reason text,
    source        text CHECK (source IN ('report', 'own')),  -- the operator's record; never sent
    comment_id    uuid,
    host          text,
    body          text,                          -- the author's own text, as it was
    state         text NOT NULL CHECK (state IN ('active', 'reversed', 'retracted', 'closed')),
    restored      boolean,
    reversed_at   timestamptz,
    decided_by    text,
    rev           integer NOT NULL DEFAULT 1,
    toast_rev     integer NOT NULL DEFAULT 0,
    seen_rev      integer NOT NULL DEFAULT 0,
    seen_by       uuid,                          -- the session whose acknowledgment counted seen_rev: its toast alone
    shown_at      timestamptz,
    appeal_until  timestamptz,
    changed_at    timestamptz NOT NULL,
    backfilled    boolean NOT NULL DEFAULT false,
    report_id     uuid,                          -- kind report: the reporter's report
    report_kind   text CHECK (report_kind IN ('message', 'comment')), -- its table (ids are unique only within one)
    outcome       text CHECK (outcome IN ('acted', 'no_action')),
    told_at       timestamptz,                   -- a push or email of it was first tried (no --mistake after)
    seen_at       timestamptz,                   -- the last acknowledgment (keeps the list's pages stable)
    lifts_seen    bigint NOT NULL DEFAULT 0      -- a comment's: its comment's lifts (comment_lifts) when it was made
);
CREATE UNIQUE INDEX mod_events_comment_active ON mod_events (comment_id) WHERE state = 'active' AND kind = 'comment';
CREATE UNIQUE INDEX mod_events_ban_active ON mod_events (account_id) WHERE state = 'active' AND kind = 'ban';
-- A reporter's entry is theirs: a client picks a report's id, and once the report is purged
-- (90 days) the id is free while the entry may stay, so the key holds the reporter too.
CREATE UNIQUE INDEX mod_events_report ON mod_events (report_kind, report_id, account_id) WHERE kind = 'report';
CREATE INDEX mod_events_account ON mod_events (account_id, changed_at);
CREATE INDEX mod_events_comment ON mod_events (comment_id) WHERE comment_id IS NOT NULL;

-- The last revision a target's decisions reached ('c:<comment id>' or
-- 'b:<account id>'), kept when a decision row goes, so a new decision's
-- revisions always start past every earlier one and a command retried with
-- an old --rev never matches it. Rows of targets that no longer exist go
-- in the retention job.
CREATE TABLE mod_targets (
    target text PRIMARY KEY,
    rev    integer NOT NULL
);
CREATE FUNCTION mod_events_keep_rev() RETURNS trigger AS $$
BEGIN
    IF OLD.kind IN ('comment', 'ban') THEN
        INSERT INTO mod_targets (target, rev)
        VALUES (CASE WHEN OLD.kind = 'comment' THEN 'c:' || OLD.comment_id ELSE 'b:' || OLD.account_id END, OLD.rev)
        ON CONFLICT (target) DO UPDATE SET rev = greatest(mod_targets.rev, EXCLUDED.rev);
    END IF;
    RETURN OLD;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER mod_events_keep_rev BEFORE DELETE ON mod_events FOR EACH ROW EXECUTE FUNCTION mod_events_keep_rev();

-- A comment decision notes its comment's count of lifted restrictions
-- (comment_lifts, kept since 0031 by a trigger on comments in the
-- restoring transaction) when it is made; a higher count later means the
-- restriction it stood for was lifted (a previous build knows nothing of
-- decisions), whatever any clock or log says (modevents.CommentIsCurrent).
CREATE FUNCTION mod_events_lifts_seen() RETURNS trigger AS $$
BEGIN
    IF NEW.kind = 'comment' THEN
        NEW.lifts_seen := coalesce((SELECT l.n FROM comment_lifts l WHERE l.comment_id = NEW.comment_id), 0);
    END IF;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER mod_events_lifts_seen BEFORE INSERT ON mod_events FOR EACH ROW EXECUTE FUNCTION mod_events_lifts_seen();

-- One appeal per decision: a hold and the removal after it are two.
CREATE TABLE mod_appeals (
    event_id    uuid NOT NULL REFERENCES mod_events (id) ON DELETE CASCADE,
    phase       text NOT NULL CHECK (phase IN ('hidden', 'removed', 'ban')),
    account_id  uuid NOT NULL,
    text        text NOT NULL,
    at          timestamptz NOT NULL,
    state       text NOT NULL CHECK (state IN ('waiting', 'upheld', 'reversed', 'withdrawn')),
    answered_at timestamptz,
    answer_code text CHECK (answer_code IN ('kept', 'rule', 'context')),
    answer_note text,
    answered_by text,
    alerted_at  timestamptz,                 -- the operator's alert mail named it (report-alerts)
    PRIMARY KEY (event_id, phase)
);
CREATE INDEX mod_appeals_waiting ON mod_appeals (at) WHERE state = 'waiting';

-- A report a decision rests on: expire_reports keeps a report with a row.
-- Keyed by kind: the two report tables' ids are unique only in their own
-- table (a client picks them).
CREATE TABLE report_holds (
    kind      text NOT NULL CHECK (kind IN ('message', 'comment')),
    report_id uuid NOT NULL,
    event_id  uuid NOT NULL REFERENCES mod_events (id) ON DELETE CASCADE,
    at        timestamptz NOT NULL,
    PRIMARY KEY (kind, report_id, event_id)
);
CREATE INDEX report_holds_event ON report_holds (event_id);

-- A report a decision rests on is also kept from the previous build's
-- expire_reports, which knows nothing of report_holds but skips a report
-- released from a hold less than 7 days ago: its hold_released_at is moved
-- to 7 days before the hold's cap (180 days after the decision). This
-- remembers the value it had, put back by the retention job once no
-- decision rests on the report.
-- Keyed by kind as well: the two report tables' ids are unique only in
-- their own table.
CREATE TABLE report_keeps (
    kind             text NOT NULL CHECK (kind IN ('message', 'comment')),
    report_id        uuid NOT NULL,
    prev_released_at timestamptz,
    kept_until       timestamptz NOT NULL,
    PRIMARY KEY (kind, report_id)
);

-- Pushes and emails still to send, each held 10 minutes so a mistake can
-- be retracted before anything leaves.
CREATE TABLE mod_outbox (
    id         bigserial PRIMARY KEY,
    event_id   uuid NOT NULL REFERENCES mod_events (id) ON DELETE CASCADE,
    account_id uuid NOT NULL,
    rev        integer NOT NULL,
    channel    text NOT NULL CHECK (channel IN ('push', 'email')),
    not_before timestamptz NOT NULL,
    state      text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'sent', 'failed', 'cancelled')),
    outcome    text,
    tries      integer NOT NULL DEFAULT 0,
    -- The devices that took a push: a retry goes to the others only. The
    -- first time one did counts toward the day's pushes, finished or not.
    pushed_to  uuid[] NOT NULL DEFAULT '{}',
    first_pushed_at timestamptz,
    created_at timestamptz NOT NULL,
    done_at    timestamptz,
    UNIQUE (event_id, rev, channel)
);
CREATE INDEX mod_outbox_due ON mod_outbox (not_before) WHERE state = 'pending';
CREATE INDEX mod_outbox_sent ON mod_outbox (account_id, first_pushed_at) WHERE first_pushed_at IS NOT NULL;

-- An id a decision, a hold or a keep still names is never taken by a new
-- comment or report, whichever build writes it: the previous build checks
-- only its own tables, so during the deploy overlap it could give an
-- expired comment's or a purged report's id to a new row, which the old
-- decision, its appeal and the operator's commands would then act on. The
-- refusal is the unique violation each handler already answers as a
-- reused id (409), named by the constraint it checks. Created before the
-- backfill takes any row lock: each trigger waits for its table's writes
-- (SHARE ROW EXCLUSIVE, under the 3 second cap), never behind its own rows.
CREATE FUNCTION mod_id_unused() RETURNS trigger AS $$
DECLARE
    rid uuid;
BEGIN
    IF TG_ARGV[0] = 'comment_row' THEN
        IF EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = NEW.id) THEN
            RAISE EXCEPTION USING ERRCODE = 'unique_violation', CONSTRAINT = TG_ARGV[1],
                MESSAGE = 'this id was used for another comment';
        END IF;
        RETURN NEW;
    END IF;
    -- Each table names its report id its own way (a field read only on its own table).
    IF TG_ARGV[0] = 'message' THEN
        rid := NEW.report_id;
    ELSE
        rid := NEW.id;
    END IF;
    IF EXISTS (SELECT 1 FROM mod_events e WHERE e.kind = 'report' AND e.report_kind = TG_ARGV[0] AND e.report_id = rid)
       OR EXISTS (SELECT 1 FROM report_holds h WHERE h.kind = TG_ARGV[0] AND h.report_id = rid)
       OR EXISTS (SELECT 1 FROM report_keeps k WHERE k.kind = TG_ARGV[0] AND k.report_id = rid) THEN
        RAISE EXCEPTION USING ERRCODE = 'unique_violation', CONSTRAINT = TG_ARGV[1],
            MESSAGE = 'this id was used for another report';
    END IF;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER comments_id_unused BEFORE INSERT ON comments FOR EACH ROW
    EXECUTE FUNCTION mod_id_unused('comment_row', 'comments_pkey');
CREATE TRIGGER comment_reports_id_unused BEFORE INSERT ON comment_reports FOR EACH ROW
    EXECUTE FUNCTION mod_id_unused('comment', 'comment_reports_pkey');
CREATE TRIGGER reports_id_unused BEFORE INSERT ON reports FOR EACH ROW
    EXECUTE FUNCTION mod_id_unused('message', 'reports_id');

-- The backfill (§6): what stands today gets its event, unshown and without
-- a toast, so each has its whole appeal window when its owner first sees
-- it. `plain-server notices backfill` runs the same steps again.

-- A ban event for every banned account that has none. Its basis is the
-- kind of report its last ban rests on, or NULL. A report counts only if
-- it names the banned account and came before the ban: a client picks
-- report ids, so an id alone can name a report about someone else.
INSERT INTO mod_events (id, account_id, kind, rule, basis, at, source, state, rev, toast_rev, changed_at, backfilled)
SELECT gen_random_uuid(), a.id, 'ban', a.ban_rule,
    (SELECT CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at)
                      AND EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN NULL  -- an id both hold: not known
                 WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at) THEN 'messages'
                 WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN 'comments' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    a.banned_at,
    (SELECT CASE WHEN s.report_id IS NOT NULL THEN 'report' ELSE 'own' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    'active', 1, 0, now(), true
FROM accounts a
WHERE a.banned_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active');

-- The held and removed comments are locked first, in id order, and each
-- insert below locks the rows it reads again (FOR UPDATE OF c: a row a
-- restore changed meanwhile is waited for and read again, and drops out
-- once visible): a restore by the previous build either committed before
-- the decision is made (it is in comment_lifts, which the decision notes,
-- and in the state read) or waits for this migration and is counted after.
SELECT 1 FROM comments WHERE state IN ('held', 'removed') ORDER BY id FOR UPDATE;

-- A hidden event for every held comment whose author exists.
INSERT INTO mod_events (id, account_id, kind, phase, auto, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled)
SELECT gen_random_uuid(), c.account_id, 'comment', 'hidden', coalesce(h.command = 'comments auto-hold', false),
    coalesce(h.at, now()),
    CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
    c.id, c.host, c.body, 'active', 1, 0, now(), true
FROM comments c
JOIN accounts a ON a.id = c.account_id
LEFT JOIN LATERAL (SELECT l.command, l.at FROM ops_log l
    WHERE l.command IN ('comments hold', 'comments auto-hold') AND (l.note = c.id::text OR l.note LIKE c.id::text || ':%')
    ORDER BY l.at DESC, l.id DESC LIMIT 1) h ON true
WHERE c.state = 'held'
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')
FOR UPDATE OF c;

-- A removed event for every comment an operator removed in the last 90
-- days whose author exists, with the rule from that removal's log row. A
-- comment its author deleted (no text) has none.
INSERT INTO mod_events (id, account_id, kind, phase, rule, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled)
SELECT gen_random_uuid(), c.account_id, 'comment', 'removed', l.rule, l.at,
    CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
    c.id, c.host, c.body, 'active', 1, 0, now(), true
FROM comments c
JOIN accounts a ON a.id = c.account_id
JOIN LATERAL (SELECT x.rule, x.at FROM ops_log x WHERE x.command = 'comments remove' AND x.note = c.id::text
    ORDER BY x.at DESC, x.id DESC LIMIT 1) l ON true
WHERE c.state = 'removed' AND c.body IS NOT NULL AND l.at > now() - interval '90 days'
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')
FOR UPDATE OF c;

-- The reports the backfilled decisions rest on. Their rows are locked
-- first, in id order, so the previous build's expire_reports cannot delete
-- one between the read and the hold: a report it deleted before the lock
-- is not found below and gets no hold; one it tries to delete after waits
-- for this migration, then sees the release time moved (below) and keeps
-- it. A ban's sanction does not say which table its report is in (a
-- client picks report ids, so both can hold one): every report with that
-- id that names the banned account and came before the ban is held, more
-- evidence, never less; one about someone else, or later, is not.
CREATE TEMPORARY TABLE ban_reports ON COMMIT DROP AS
SELECT e.id AS event_id, e.at, s.report_id, e.account_id, s.at AS sanctioned FROM mod_events e
JOIN LATERAL (SELECT x.report_id, x.at FROM sanctions x WHERE x.account_id = e.account_id AND x.kind = 'ban'
    ORDER BY x.at DESC, x.id DESC LIMIT 1) s ON s.report_id IS NOT NULL
WHERE e.backfilled AND e.kind = 'ban' AND e.at > now() - interval '180 days';
SELECT 1 FROM reports r WHERE EXISTS (SELECT 1 FROM ban_reports b WHERE b.report_id = r.report_id
    AND b.account_id = ANY (r.reported) AND r.received_at <= b.sanctioned)
ORDER BY r.report_id FOR UPDATE OF r;
SELECT 1 FROM comment_reports r
WHERE EXISTS (SELECT 1 FROM mod_events e WHERE e.backfilled AND e.kind = 'comment' AND e.comment_id = r.comment_id
    AND e.at > now() - interval '180 days')
   OR EXISTS (SELECT 1 FROM ban_reports b WHERE b.report_id = r.id
    AND (r.author IS NULL OR r.author = b.account_id) AND r.created_at <= b.sanctioned)
ORDER BY r.id FOR UPDATE OF r;
INSERT INTO report_holds (kind, report_id, event_id, at)
SELECT 'comment', r.id, e.id, e.at FROM mod_events e JOIN comment_reports r ON r.comment_id = e.comment_id
WHERE e.backfilled AND e.kind = 'comment' AND e.at > now() - interval '180 days'
ON CONFLICT DO NOTHING;
INSERT INTO report_holds (kind, report_id, event_id, at)
SELECT 'message', r.report_id, b.event_id, b.at FROM ban_reports b JOIN reports r ON r.report_id = b.report_id
    AND b.account_id = ANY (r.reported) AND r.received_at <= b.sanctioned
UNION ALL
SELECT 'comment', r.id, b.event_id, b.at FROM ban_reports b JOIN comment_reports r ON r.id = b.report_id
    AND (r.author IS NULL OR r.author = b.account_id) AND r.created_at <= b.sanctioned
ON CONFLICT DO NOTHING;

-- The reports those decisions rest on are kept from the previous build's
-- retention too (report_keeps above).
INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until)
SELECT 'message', r.report_id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN reports r ON h.kind = 'message' AND r.report_id = h.report_id GROUP BY r.report_id, r.hold_released_at
UNION ALL
SELECT 'comment', r.id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN comment_reports r ON h.kind = 'comment' AND r.id = h.report_id GROUP BY r.id, r.hold_released_at;
UPDATE reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE k.kind = 'message' AND r.report_id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
UPDATE comment_reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE k.kind = 'comment' AND r.id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
