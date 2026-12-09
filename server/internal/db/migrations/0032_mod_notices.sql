-- Moderation notices and appeals (docs/research/mod-notices-design.md §6, §9). 0031 is
-- another lane's (new-device-journey); this one is independent of it.
-- One event per restriction of a person's comment or account, the person's
-- appeals, the reports a decision rests on, and the notices still to send.
-- Additive only: new tables, one defaulted column, no foreign key to a table
-- the previous build writes, so its Delete Account and its moderation
-- commands keep working during the deploy overlap. What they do then
-- without an event is repaired by the daily expire_mod_events job (and by
-- `plain-server notices backfill`, safe to run at any time).

-- The only change to existing tables is a revision on the three report
-- tables (below): a NOT NULL column with a constant default (no rewrite)
-- and a trigger. Their brief ACCESS EXCLUSIVE lock is on the report
-- tables only, never on accounts or comments. The cap is kept as in 0030:
-- past 3 seconds of waiting this migration rolls back and db.Migrate tries
-- again.
SET LOCAL lock_timeout = '3s';

-- A report's revision: it rises whenever its state or outcome changes, by
-- any build (the trigger also counts the previous build's closes during the
-- deploy overlap). `reports close --rev` must name it, so a delayed close
-- never overwrites a newer one.
ALTER TABLE reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
ALTER TABLE comment_reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
ALTER TABLE ai_reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
CREATE FUNCTION report_rev() RETURNS trigger AS $$
BEGIN
    NEW.rev := OLD.rev + 1;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER reports_rev BEFORE UPDATE ON reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
CREATE TRIGGER comment_reports_rev BEFORE UPDATE ON comment_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
CREATE TRIGGER ai_reports_rev BEFORE UPDATE ON ai_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();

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
    shown_at      timestamptz,
    appeal_until  timestamptz,
    changed_at    timestamptz NOT NULL,
    backfilled    boolean NOT NULL DEFAULT false,
    report_id     uuid,                          -- kind report: the reporter's report
    outcome       text CHECK (outcome IN ('acted', 'no_action')),
    told_at       timestamptz,                   -- a push or email of it was first tried (no --mistake after)
    seen_at       timestamptz                    -- the last acknowledgment (keeps the list's pages stable)
);
CREATE UNIQUE INDEX mod_events_comment_active ON mod_events (comment_id) WHERE state = 'active' AND kind = 'comment';
CREATE UNIQUE INDEX mod_events_ban_active ON mod_events (account_id) WHERE state = 'active' AND kind = 'ban';
CREATE UNIQUE INDEX mod_events_report ON mod_events (report_id) WHERE kind = 'report';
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
CREATE TABLE report_holds (
    report_id uuid NOT NULL,
    event_id  uuid NOT NULL REFERENCES mod_events (id) ON DELETE CASCADE,
    at        timestamptz NOT NULL,
    PRIMARY KEY (report_id, event_id)
);
CREATE INDEX report_holds_event ON report_holds (event_id);

-- A report a decision rests on is also kept from the previous build's
-- expire_reports, which knows nothing of report_holds but skips a report
-- released from a hold less than 7 days ago: its hold_released_at is moved
-- to 7 days before the hold's cap (180 days after the decision). This
-- remembers the value it had, put back by the retention job once no
-- decision rests on the report.
CREATE TABLE report_keeps (
    report_id        uuid PRIMARY KEY,
    prev_released_at timestamptz,
    kept_until       timestamptz NOT NULL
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
    created_at timestamptz NOT NULL,
    done_at    timestamptz,
    UNIQUE (event_id, rev, channel)
);
CREATE INDEX mod_outbox_due ON mod_outbox (not_before) WHERE state = 'pending';
CREATE INDEX mod_outbox_sent ON mod_outbox (account_id, done_at) WHERE state = 'sent' AND channel = 'push';

-- The backfill (§6): what stands today gets its event, unshown and without
-- a toast, so each has its whole appeal window when its owner first sees
-- it. `plain-server notices backfill` runs the same steps again.

-- A ban event for every banned account that has none. Its basis is the
-- kind of report its last ban rests on, or NULL.
INSERT INTO mod_events (id, account_id, kind, rule, basis, at, source, state, rev, toast_rev, changed_at, backfilled)
SELECT gen_random_uuid(), a.id, 'ban', a.ban_rule,
    (SELECT CASE WHEN EXISTS (SELECT 1 FROM reports r WHERE r.report_id = s.report_id) THEN 'messages'
                 WHEN EXISTS (SELECT 1 FROM comment_reports r WHERE r.id = s.report_id) THEN 'comments' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    a.banned_at,
    (SELECT CASE WHEN s.report_id IS NOT NULL THEN 'report' ELSE 'own' END
       FROM sanctions s WHERE s.account_id = a.id AND s.kind = 'ban' ORDER BY s.at DESC, s.id DESC LIMIT 1),
    'active', 1, 0, now(), true
FROM accounts a
WHERE a.banned_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.account_id = a.id AND e.kind = 'ban' AND e.state = 'active');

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
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active');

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
  AND NOT EXISTS (SELECT 1 FROM mod_events e WHERE e.comment_id = c.id AND e.kind = 'comment' AND e.state = 'active');

-- The reports the backfilled comment decisions rest on.
INSERT INTO report_holds (report_id, event_id, at)
SELECT r.id, e.id, e.at FROM mod_events e JOIN comment_reports r ON r.comment_id = e.comment_id
WHERE e.backfilled AND e.kind = 'comment' AND e.at > now() - interval '180 days'
ON CONFLICT DO NOTHING;
INSERT INTO report_holds (report_id, event_id, at)
SELECT s.report_id, e.id, e.at FROM mod_events e
JOIN LATERAL (SELECT x.report_id FROM sanctions x WHERE x.account_id = e.account_id AND x.kind = 'ban'
    ORDER BY x.at DESC, x.id DESC LIMIT 1) s ON s.report_id IS NOT NULL
WHERE e.backfilled AND e.kind = 'ban' AND e.at > now() - interval '180 days'
ON CONFLICT DO NOTHING;

-- The reports those decisions rest on are kept from the previous build's
-- retention too (report_keeps above).
INSERT INTO report_keeps (report_id, prev_released_at, kept_until)
SELECT r.report_id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN reports r ON r.report_id = h.report_id GROUP BY r.report_id, r.hold_released_at
UNION ALL
SELECT r.id, r.hold_released_at, max(h.at) + interval '173 days'
FROM report_holds h JOIN comment_reports r ON r.id = h.report_id GROUP BY r.id, r.hold_released_at;
UPDATE reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE r.report_id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
UPDATE comment_reports r SET hold_released_at = k.kept_until FROM report_keeps k
WHERE r.id = k.report_id AND (r.hold_released_at IS NULL OR r.hold_released_at < k.kept_until);
