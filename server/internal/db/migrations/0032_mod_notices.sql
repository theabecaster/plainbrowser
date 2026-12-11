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
-- taken on one; the backfill writes only report rows' hold_released_at
-- (row locks) and locks the banned accounts' and the held and removed
-- comments' rows while it reads them. The reports' revision and the targets' change counts are
-- 0031, before it, in their own short transaction. The cap is kept as in 0030: past 3 seconds of waiting this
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
    inferred      boolean NOT NULL DEFAULT false,  -- its phase and rule as the backfill read them (state, log), not an operator's (review 85)
    report_id     uuid,                          -- kind report: the reporter's report
    report_kind   text CHECK (report_kind IN ('message', 'comment')), -- its table (ids are unique only within one)
    outcome       text CHECK (outcome IN ('acted', 'no_action')),
    told_at       timestamptz,                   -- a push or email of it was first tried (no --mistake after)
    seen_at       timestamptz,                   -- the last acknowledgment (keeps the list's pages stable)
    changes_seen  bigint NOT NULL DEFAULT 0      -- its target's change count (target_changes) at its last revision
);
CREATE UNIQUE INDEX mod_events_comment_active ON mod_events (comment_id) WHERE state = 'active' AND kind = 'comment';
CREATE UNIQUE INDEX mod_events_ban_active ON mod_events (account_id) WHERE state = 'active' AND kind = 'ban';
-- A reporter's entry is theirs: a client picks a report's id, and once the report is purged
-- (90 days) the id is free while the entry may stay, so the key holds the reporter too.
CREATE UNIQUE INDEX mod_events_report ON mod_events (report_kind, report_id, account_id) WHERE kind = 'report';
CREATE INDEX mod_events_account ON mod_events (account_id, changed_at);
CREATE INDEX mod_events_comment ON mod_events (comment_id) WHERE comment_id IS NOT NULL;

-- The highest revision any deleted decision reached (a comment's or a
-- ban's), kept when a decision row goes: a new decision on any target
-- starts past it and past the target's own, so a command retried with an
-- old --rev never matches it, even once everything about the old decision
-- is gone and the target's id is used again (a client picks a comment's
-- id). One number for all targets (reviews 68, 69, 86): it names no
-- comment, account or date (docs/privacy.md promises none is kept past
-- retention). (An account's generation never repeats through 0031's stamp
-- floor, not this one.)
-- Rows are only added, never updated, so no deletion waits for
-- another's lock (review 71); one is added only above the highest so far,
-- and the retention job deletes every row under the highest (review 73),
-- which never lowers it.
CREATE TABLE mod_floor (
    rev integer NOT NULL
);
CREATE INDEX mod_floor_rev ON mod_floor (rev);
CREATE FUNCTION mod_events_keep_rev() RETURNS trigger AS $$
BEGIN
    IF OLD.kind IN ('comment', 'ban') THEN
        -- Floor writes one at a time (review 95-1; modevents.LockFloor, which
        -- every deleting path takes first: here only as a guard).
        PERFORM pg_advisory_xact_lock(31032, 0);
        INSERT INTO mod_floor (rev) SELECT OLD.rev WHERE OLD.rev > (SELECT coalesce(max(rev), 0) FROM mod_floor);
    END IF;
    RETURN OLD;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER mod_events_keep_rev BEFORE DELETE ON mod_events FOR EACH ROW EXECUTE FUNCTION mod_events_keep_rev();

-- A decision notes its target's change count (target_changes, kept since
-- 0031 by triggers in the changing transaction) when it is made and at each
-- new revision: this build changes a target first, then its decision, in
-- one transaction. A count that moved on since means a previous build
-- changed the target without a decision; whatever it did, the decision no
-- longer describes it (modevents.Lock) until the backfill decides again.
CREATE FUNCTION mod_events_changes_seen() RETURNS trigger AS $$
BEGIN
    IF NEW.kind IN ('comment', 'ban') AND (TG_OP = 'INSERT' OR NEW.rev IS DISTINCT FROM OLD.rev) THEN
        NEW.changes_seen := coalesce((SELECT t.n FROM target_changes t
            WHERE t.target = CASE WHEN NEW.kind = 'comment' THEN 'c:' || NEW.comment_id ELSE 'b:' || NEW.account_id END), 0);
    END IF;
    -- A decision of a comment made or revised ends the wait 0031's
    -- comments_kept began for its reports (review 97-3): from now on that
    -- decision's own holds keep them.
    IF NEW.kind = 'comment' AND (TG_OP = 'INSERT' OR NEW.rev IS DISTINCT FROM OLD.rev) THEN
        UPDATE report_keeps k SET waits_since = NULL FROM comment_reports r
        WHERE k.kind = 'comment' AND k.report_id = r.id AND r.comment_id = NEW.comment_id AND k.waits_since IS NOT NULL;
    END IF;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER mod_events_changes_seen BEFORE INSERT OR UPDATE OF rev ON mod_events FOR EACH ROW EXECUTE FUNCTION mod_events_changes_seen();

-- A decision made, changed or deleted is a change of its target: its stamp
-- moves (0031's target_stamps), whichever path writes the row, retention
-- included. A change is any write of what the decision is (its state,
-- revision, phase, rule, silence or target); the person's own reads of it
-- (seen, shown, the appeal window, told) are not.
CREATE FUNCTION mod_events_stamped() RETURNS trigger AS $$
BEGIN
    IF TG_OP <> 'INSERT' AND OLD.kind IN ('comment', 'ban') THEN
        PERFORM stamp_target(CASE WHEN OLD.kind = 'comment' THEN 'c:' || OLD.comment_id ELSE 'b:' || OLD.account_id END);
    END IF;
    IF TG_OP <> 'DELETE' AND NEW.kind IN ('comment', 'ban') THEN
        PERFORM stamp_target(CASE WHEN NEW.kind = 'comment' THEN 'c:' || NEW.comment_id ELSE 'b:' || NEW.account_id END);
    END IF;
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER mod_events_stamped AFTER INSERT OR DELETE ON mod_events FOR EACH ROW EXECUTE FUNCTION mod_events_stamped();
CREATE TRIGGER mod_events_restamped AFTER UPDATE ON mod_events FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.rev IS DISTINCT FROM NEW.rev OR OLD.phase IS DISTINCT FROM NEW.phase
          OR OLD.rule IS DISTINCT FROM NEW.rule OR OLD.silent IS DISTINCT FROM NEW.silent OR OLD.kind IS DISTINCT FROM NEW.kind
          OR OLD.comment_id IS DISTINCT FROM NEW.comment_id OR OLD.account_id IS DISTINCT FROM NEW.account_id)
    EXECUTE FUNCTION mod_events_stamped();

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

-- report_keeps, the keep of a report from the previous build's retention,
-- is 0031's (review 91-3).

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

-- The backfill (§6): what stands today gets its event, unshown and without
-- a toast, so each has its whole appeal window when its owner first sees
-- it. `plain-server notices backfill` runs the same steps again.

-- A ban event for every banned account that has none. Its basis is the
-- kind of report its last ban rests on, or NULL. A report counts only if
-- it names the banned account and came before the ban: a client picks
-- report ids, so an id alone can name a report about someone else.
-- The banned accounts are locked first, in id order, and the insert locks
-- the rows it reads again (FOR NO KEY UPDATE OF a), as the comments' below:
-- the decision's trigger reads the account's change count in a snapshot of
-- its own, so a ban the previous build replaced between the read and the
-- trigger would pair the old ban's rule and time with the new ban's count,
-- and Lock would take the old ban for the one in force. With the lock, a
-- ban or unban by that build either committed before (in the ban read and
-- in the count) or waits for this migration and is counted after.
SELECT 1 FROM accounts WHERE banned_at IS NOT NULL ORDER BY id FOR NO KEY UPDATE;
INSERT INTO mod_events (id, account_id, kind, rule, basis, at, source, state, rev, toast_rev, changed_at, backfilled, inferred)
SELECT gen_random_uuid(), a.id, 'ban', a.ban_rule,
    (SELECT CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at)
                      AND EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN NULL  -- an id both hold: not known
                 WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id AND s.account_id = ANY (r.reported) AND r.received_at <= s.at) THEN 'messages'
                 WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id AND (r.author IS NULL OR r.author = s.account_id) AND r.created_at <= s.at) THEN 'comments' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    a.banned_at,
    (SELECT CASE WHEN s.report_id IS NOT NULL THEN 'report' ELSE 'own' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    'active', 1, 0, now(), true, true
FROM accounts a
WHERE a.banned_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active')
FOR NO KEY UPDATE OF a;

-- The held and removed comments are locked first, in id order, and each
-- insert below locks the rows it reads again (FOR UPDATE OF c: a row a
-- restore changed meanwhile is waited for and read again, and drops out
-- once visible): a change by the previous build either committed before
-- the decision is made (it is in the count the decision notes, and in the
-- state read) or waits for this migration and is counted after.
SELECT 1 FROM comments WHERE state IN ('held', 'removed') ORDER BY id FOR UPDATE;
-- Then their reports, in id order, before any decision is made (review
-- 99-2): a decision's trigger ends the wait of its comment's reports' keeps
-- (report_keeps.waits_since), and the previous build's release of a report
-- takes the report's row, then its keep (0031's report_kept); with the
-- reports held first, neither waits for the other in a cycle.
SELECT 1 FROM comment_reports r JOIN comments c ON c.id = r.comment_id
WHERE c.state IN ('held', 'removed') ORDER BY r.id FOR UPDATE OF r;

-- A hidden event for every held comment whose author exists. Each
-- comment's last hold in the log is found in one pass over the log (a
-- note is the comment's id, or its id and a colon), not one per comment.
WITH h AS (
    SELECT DISTINCT ON (split_part(l.note, ':', 1)) split_part(l.note, ':', 1) AS comment, l.command, l.at, l.note
    FROM ops_log l
    WHERE l.command IN ('comments hold', 'comments auto-hold') AND l.note IS NOT NULL
    ORDER BY split_part(l.note, ':', 1), l.at DESC, l.id DESC)
INSERT INTO mod_events (id, account_id, kind, phase, auto, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled, inferred)
SELECT gen_random_uuid(), c.account_id, 'comment', 'hidden',
    -- Automatic only with three reporters or more (modevents.AutoReporters):
    -- the count is in the hold's log note, "<id>: <n> reporters (...)".
    coalesce(h.command = 'comments auto-hold' AND coalesce(substring(h.note from ': ([0-9]+) reporters')::int, 0) >= 3, false),
    coalesce(h.at, now()),
    CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
    c.id, c.host, c.body, 'active', 1, 0, now(), true, true
FROM comments c
JOIN accounts a ON a.id = c.account_id
LEFT JOIN h ON h.comment = c.id::text
WHERE c.state = 'held'
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active')
FOR UPDATE OF c;

-- A removed event for every comment an operator removed in the last 90
-- days whose author exists, with the rule from that removal's log row. A
-- comment its author deleted (no text) has none. Each comment's last
-- removal in the log is found in one pass over the log as well.
WITH l AS (
    SELECT DISTINCT ON (x.note) x.note, x.rule, x.at
    FROM ops_log x
    WHERE x.command = 'comments remove' AND x.note IS NOT NULL
    ORDER BY x.note, x.at DESC, x.id DESC)
INSERT INTO mod_events (id, account_id, kind, phase, rule, at, source, comment_id, host, body, state, rev, toast_rev, changed_at, backfilled, inferred)
SELECT gen_random_uuid(), c.account_id, 'comment', 'removed', l.rule, l.at,
    CASE WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.comment_id = c.id) THEN 'report' ELSE 'own' END,
    c.id, c.host, c.body, 'active', 1, 0, now(), true, true
FROM comments c
JOIN accounts a ON a.id = c.account_id
JOIN l ON l.note = c.id::text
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
-- retention too (0031's report_keeps). A ban the previous build made after
-- 0031 kept its report already (sanctions_kept): that keep stays, with the
-- release time it remembered, and lasts to the later end.
INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until)
SELECT 'message', r.report_id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN reports r ON h.kind = 'message' AND r.report_id = h.report_id GROUP BY r.report_id, r.hold_released_at
UNION ALL
SELECT 'comment', r.id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN comment_reports r ON h.kind = 'comment' AND r.id = h.report_id GROUP BY r.id, r.hold_released_at
ON CONFLICT (kind, report_id) DO UPDATE SET kept_until = greatest(report_keeps.kept_until, EXCLUDED.kept_until);
-- The keep's own writes (0031's report_kept passes them unchanged).
SELECT set_config('plain.keep_write', 'on', true);
UPDATE reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE k.kind = 'message' AND r.report_id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
UPDATE comment_reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE k.kind = 'comment' AND r.id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
SELECT set_config('plain.keep_write', 'off', true);
