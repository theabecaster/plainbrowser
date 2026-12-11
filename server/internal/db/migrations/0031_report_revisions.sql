-- A report's revision (docs/research/mod-notices-design.md §15): it rises
-- whenever the report's state or outcome changes, by any build (the
-- trigger also counts the previous build's closes during the deploy
-- overlap). `reports close --rev` must name it, so a delayed close never
-- overwrites a newer one. Revisions come from one sequence, at insert and
-- at each change, so no two reports ever share one: a client picks a
-- report's id, and a report purged and sent again under that id never
-- takes a revision an operator read of the old one (rows from before this
-- migration keep 1; the sequence starts at 2).
--
-- Its own migration, before mod_notices (0032), so its locks are held only
-- for these few statements, until it commits: ACCESS EXCLUSIVE on the three
-- report tables (a NOT NULL column with a constant default, no table
-- rewrite, and a trigger each) and on sanctions (small, written only by
-- ban and unban; a column and a trigger), and SHARE ROW EXCLUSIVE on comments and on
-- accounts (a trigger each: reads and row locks go on, writes wait).
-- Nothing else in this transaction. Past 3 seconds of waiting for any one
-- lock it rolls back and db.Migrate tries again, as 0018 does.
--
-- The change count of a moderation target (target_changes): a comment
-- ('c:<id>') counts every insert, delete and change of its state or of
-- whether it has text; an account ('b:<id>') every change of its ban. The
-- triggers count in the changing transaction, under the row's lock,
-- whichever build writes. A decision notes its target's count (0032), and
-- is the target's only while the two agree (modevents.Lock): the previous
-- build changes targets without decisions during the deploy overlap, and
-- what it changed no longer matters, only that it did. They are here,
-- before any decision exists, so every change after a decision is counted.
--
-- The id triggers (review 51) refuse a new comment or report whose id a
-- decision, a hold or a keep still names, whichever build writes it: the
-- previous build checks only its own tables, so during the deploy overlap it
-- could give an expired comment's or a purged report's id to a new row,
-- which the old decision, its appeal and the operator's commands would then
-- act on. The refusal is the unique violation each handler already answers
-- as a reused id (409), named by the constraint it checks. They are here, on
-- the locks this migration takes anyway and before any decision exists, so
-- every id is guarded from the moment mod_notices commits its first
-- decision; until those tables exist they let every insert through.
--
-- The keep trigger (review 64) holds a kept report's release time in place
-- against either build's release (below, beside the id triggers), so the
-- previous build's retention never deletes a report a decision rests on. A ban
-- keeps its report at once (sanctions_kept, at the end), whichever build bans,
-- and a hold or removal its comment's reports (comments_kept).
SET LOCAL lock_timeout = '3s';

ALTER TABLE reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
ALTER TABLE comment_reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
ALTER TABLE ai_reports ADD COLUMN rev integer NOT NULL DEFAULT 1;
-- The kind of report a ban rests on ('message' or 'comment'): the two
-- tables' ids are unique only within each (a client picks them). NULL for
-- a ban without a report and for one the previous build wrote, whose
-- report is then looked for in both tables. A nullable column with no
-- default: no table rewrite.
ALTER TABLE sanctions ADD COLUMN report_kind text;
CREATE SEQUENCE report_revs START 2;
CREATE FUNCTION report_rev() RETURNS trigger AS $$
BEGIN
    NEW.rev := nextval('report_revs');
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER reports_rev_first BEFORE INSERT ON reports FOR EACH ROW EXECUTE FUNCTION report_rev();
CREATE TRIGGER comment_reports_rev_first BEFORE INSERT ON comment_reports FOR EACH ROW EXECUTE FUNCTION report_rev();
CREATE TRIGGER ai_reports_rev_first BEFORE INSERT ON ai_reports FOR EACH ROW EXECUTE FUNCTION report_rev();
-- The operator's hold counts too (review 92-2: `reports hold --rev`): a
-- release replayed after a new hold must not lift it. The keep's writes of
-- hold_released_at alone do not.
CREATE TRIGGER reports_rev BEFORE UPDATE ON reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome
          OR OLD.hold IS DISTINCT FROM NEW.hold OR OLD.hold_reason IS DISTINCT FROM NEW.hold_reason) EXECUTE FUNCTION report_rev();
CREATE TRIGGER comment_reports_rev BEFORE UPDATE ON comment_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome
          OR OLD.hold IS DISTINCT FROM NEW.hold OR OLD.hold_reason IS DISTINCT FROM NEW.hold_reason) EXECUTE FUNCTION report_rev();
CREATE TRIGGER ai_reports_rev BEFORE UPDATE ON ai_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
-- A row outlives its comment (a thread that expired), so a decision of a
-- comment that is gone still compares with it; the retention job drops a
-- row nothing names any more. last is the last change's kind: a decision
-- whose comment's only change since is its deletion still stands, alone.
CREATE TABLE target_changes (
    target text PRIMARY KEY,
    n      bigint NOT NULL,
    last   text NOT NULL CHECK (last IN ('insert', 'update', 'delete'))
);
CREATE FUNCTION target_changed() RETURNS trigger AS $$
DECLARE
    k text;
BEGIN
    IF TG_TABLE_NAME = 'accounts' THEN
        k := 'b:' || NEW.id;
    ELSIF TG_OP = 'DELETE' THEN
        k := 'c:' || OLD.id;
    ELSE
        k := 'c:' || NEW.id;
    END IF;
    IF TG_OP = 'INSERT' THEN
        -- A new comment's id has no count; one taken again after a delete
        -- moves the count its earlier comment left.
        UPDATE target_changes SET n = n + 1, last = 'insert' WHERE target = k;
    ELSE
        INSERT INTO target_changes (target, n, last) VALUES (k, 1, lower(TG_OP))
        ON CONFLICT (target) DO UPDATE SET n = target_changes.n + 1, last = EXCLUDED.last;
    END IF;
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER comments_changed AFTER INSERT OR DELETE ON comments FOR EACH ROW EXECUTE FUNCTION target_changed();
-- A target's stamp (the lead's ruling, 2026-12-11, after reviews 97 and
-- 99): what the operator's token of a comment or an account names. Every
-- write that changes the target or one of its decisions, by either build,
-- sets it to the next value of one sequence, in the writing transaction:
-- each move of the change count here (target_changes_stamped), and each
-- decision made, changed or deleted (0032's mod_events_stamped). A sequence
-- never gives a value twice, so a token read before a change never matches
-- one read after it, whatever the change was. A row goes only when
-- retention lets its target go: a comment's once the comment and every
-- decision naming it are gone (a comment's token also names its
-- incarnation, which no later comment has), an account's when its ban
-- count is forgotten or the account is gone. Then the stamp floor takes a
-- fresh value of the sequence, under the floor's lock (modevents.LockFloor),
-- and an account with no stamp reads the floor: its token never comes
-- back either. Rows are only added to the floor, never updated; retention
-- deletes every row under the highest.
CREATE SEQUENCE target_stamp;
CREATE TABLE target_stamps (
    target text PRIMARY KEY,
    stamp  bigint NOT NULL
);
CREATE TABLE stamp_floor (
    stamp bigint NOT NULL
);
CREATE INDEX stamp_floor_stamp ON stamp_floor (stamp);
-- stamp_target sets the target's stamp. The value is drawn before the row's
-- lock is granted, so two writers of one target may store theirs out of
-- order; each value is still stored once only, which is all a token needs.
CREATE FUNCTION stamp_target(k text) RETURNS void AS $$
    INSERT INTO target_stamps (target, stamp) VALUES (k, nextval('target_stamp'))
    ON CONFLICT (target) DO UPDATE SET stamp = EXCLUDED.stamp;
$$ LANGUAGE sql;
CREATE FUNCTION target_stamped() RETURNS trigger AS $$
BEGIN
    PERFORM stamp_target(NEW.target);
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER target_changes_stamped AFTER INSERT OR UPDATE OF n ON target_changes FOR EACH ROW
    EXECUTE FUNCTION target_stamped();
-- A comment's incarnation (lead 2026-12-11, review 89): a number the
-- database gives every comment it inserts, from either build, that no other
-- comment under any id ever has, so an operator's command names the comment
-- read, never one posted again under its id (even in the same microsecond).
-- The row goes with its comment (ON DELETE CASCADE): nothing outlives it.
-- Comments from before this migration have none; their token is their time
-- of posting, which no comment posted again (numbered) ever shares.
CREATE SEQUENCE comment_incarnation;
CREATE TABLE comment_incarnations (
    comment_id uuid PRIMARY KEY REFERENCES comments (id) ON DELETE CASCADE,
    n          bigint NOT NULL
);
CREATE FUNCTION comment_incarnated() RETURNS trigger AS $$
BEGIN
    INSERT INTO comment_incarnations (comment_id, n) VALUES (NEW.id, nextval('comment_incarnation'));
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER comments_incarnated AFTER INSERT ON comments FOR EACH ROW EXECUTE FUNCTION comment_incarnated();
-- A write of a moderation state counts even when the state stays (review
-- 72): the previous build removes a removed comment again under another
-- rule (its ops log has the rule; the row only its state), and that is a
-- new decision. This build writes such a state only as part of a decision.
CREATE TRIGGER comments_state_changed AFTER UPDATE OF state, body ON comments FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR (OLD.body IS NULL) <> (NEW.body IS NULL)
          OR NEW.state IN ('held', 'removed')) EXECUTE FUNCTION target_changed();
-- The previous build writes a comment's hold, remove or restore and its log
-- row (note: the comment's id; the rule a removal's) in two transactions
-- (review 76). The log row is a change of the comment too: a backfill that
-- ran between the two read the state with the earlier log row's rule, and
-- the count moving again makes it decide again with the right one. This
-- build's own log rows go with their decision and mark their transaction
-- (plain.own_log, ops.logRowIn); the previous build never sets it.
CREATE FUNCTION ops_log_moved() RETURNS trigger AS $$
BEGIN
    IF current_setting('plain.own_log', true) = 'on' THEN
        RETURN NULL;
    END IF;
    IF NEW.command IN ('comments hold', 'comments remove', 'comments restore')
       AND NEW.note ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        -- The comment's lock first (review 77), as every change of it takes:
        -- a backfill holds it from its read of the log to its decision, so
        -- the count lands before the read or after the decision.
        PERFORM 1 FROM comments WHERE id = NEW.note::uuid FOR SHARE;
        -- Only a decision whose phase and rule the backfill inferred from
        -- the log (inferred, 0032) can rest on a row that was not there yet
        -- (reviews 84, 85). A decision an operator of this build made or
        -- changed last, or one the row agrees with and that is dated at or
        -- after it, stands: the row describes a change it already replaced
        -- or matched. One inferred from an older row is decided again from
        -- this one, with its time and its evidence (review 94-1: a hold long
        -- ago, restored, held again by that build with the backfill between
        -- its state and this row). The comment's state writes are counted on
        -- their own.
        -- (Its own statement, prepared only once mod_notices made the table.)
        IF to_regclass('mod_events') IS NOT NULL THEN
            IF EXISTS (SELECT 1 FROM mod_events e
                WHERE e.kind = 'comment' AND e.comment_id = NEW.note::uuid AND e.state = 'active'
                  AND (NOT e.inferred
                       OR (e.at >= NEW.at
                           AND ((NEW.command = 'comments remove' AND e.phase = 'removed' AND e.rule IS NOT DISTINCT FROM NEW.rule)
                                OR (NEW.command = 'comments hold' AND e.phase = 'hidden'))))) THEN
                RETURN NULL;
            END IF;
        END IF;
        INSERT INTO target_changes (target, n, last) VALUES ('c:' || NEW.note, 1, 'update')
        ON CONFLICT (target) DO UPDATE SET n = target_changes.n + 1, last = 'update';
    END IF;
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER ops_log_moved AFTER INSERT ON ops_log FOR EACH ROW EXECUTE FUNCTION ops_log_moved();
CREATE TRIGGER accounts_ban_changed AFTER UPDATE OF banned_at, ban_rule ON accounts FOR EACH ROW
    WHEN (OLD.banned_at IS DISTINCT FROM NEW.banned_at OR OLD.ban_rule IS DISTINCT FROM NEW.ban_rule) EXECUTE FUNCTION target_changed();
-- Every ban or unban record is a change of the account's ban, by either
-- build, so the account's generation moves with it: of an account whose row
-- is gone (deleted: its tombstones and the bucket's object are its ban,
-- review 93-1), and of a live one too, whose row may not change (the
-- previous build bans a banned account again on another report with the
-- same rule: the same banned_at and ban_rule, a new record and object,
-- review 112-1). This build writes the record before the decision, so its
-- own decision notes the count after it.
CREATE FUNCTION sanction_counted() RETURNS trigger AS $$
BEGIN
    INSERT INTO target_changes (target, n, last) VALUES ('b:' || NEW.account_id, 1, 'update')
    ON CONFLICT (target) DO UPDATE SET n = target_changes.n + 1, last = 'update';
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER sanctions_counted AFTER INSERT ON sanctions FOR EACH ROW EXECUTE FUNCTION sanction_counted();

CREATE FUNCTION mod_id_unused() RETURNS trigger AS $$
DECLARE
    rid uuid;
BEGIN
    -- Nothing names an id before mod_notices has made its tables (committed).
    IF to_regclass('mod_events') IS NULL THEN
        RETURN NEW;
    END IF;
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

-- A report a decision rests on is also kept from the previous build's
-- expire_reports, which knows nothing of report_holds but skips a report
-- released from a hold less than 7 days ago: its hold_released_at is moved
-- to 7 days before the hold's cap (180 days after the decision). This
-- remembers the value it had, put back by the retention job once no
-- decision rests on the report. Keyed by kind: the two report tables' ids
-- are unique only in their own table. Here, not in mod_notices (review
-- 91-3): a ban the previous build makes while mod_notices runs (its tables
-- not yet visible to other transactions) keeps its report all the same
-- (sanctions_kept, below). It stays empty until a ban or a decision.
-- waits_since: comments_kept made or renewed the keep for a hold or
-- removal with no decision yet (review 97-3); any decision of that comment
-- clears it (0032's mod_events_changes_seen). Only then does the retention
-- job wait for the comment's decision (modevents' commentWaits): a keep
-- another decision made never does.
CREATE TABLE report_keeps (
    kind             text NOT NULL CHECK (kind IN ('message', 'comment')),
    report_id        uuid NOT NULL,
    prev_released_at timestamptz,
    kept_until       timestamptz NOT NULL,
    waits_since      timestamptz,
    PRIMARY KEY (kind, report_id)
);

-- A kept report's release time (review 64): while a decision rests on a
-- report, report_keeps holds its hold_released_at at kept_until, so the
-- previous build's retention (which skips a report released less than 7
-- days ago) keeps it too. Every release time written while the keep row
-- exists, by either build (the previous build's `reports hold <id> off`
-- writes now), whatever its value, is remembered as the report's own
-- release (prev_released_at; reviews 65 and 67), and the report keeps the
-- later of it and kept_until, so neither the keep nor the release's own 7
-- days is cut short. The keep's own writes (modevents.KeepReports, 0032's
-- backfill) mark their transaction (plain.keep_write, set_config local)
-- and pass unchanged; the previous build never sets it. The retention job
-- puts the release back once nothing rests on the report
-- (modevents.releaseKeeps deletes the keep row first, so its write goes
-- through). Under the report row's lock, then the keep row's:
-- the package's order. Here beside the id triggers, on the lock this
-- migration takes anyway; a report with no keep passes unchanged.
CREATE FUNCTION report_kept() RETURNS trigger AS $$
DECLARE
    rid uuid;
    kept timestamptz;
BEGIN
    IF current_setting('plain.keep_write', true) = 'on' THEN
        RETURN NEW;
    END IF;
    -- Each table names its report id its own way (a field read only on its own table).
    IF TG_ARGV[0] = 'message' THEN
        rid := NEW.report_id;
    ELSE
        rid := NEW.id;
    END IF;
    UPDATE report_keeps k SET prev_released_at = NEW.hold_released_at
    WHERE k.kind = TG_ARGV[0] AND k.report_id = rid
    RETURNING k.kept_until INTO kept;
    IF FOUND THEN
        NEW.hold_released_at := greatest(NEW.hold_released_at, kept);
    END IF;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
-- Every write that names the column, even of the value it has.
CREATE TRIGGER comment_reports_kept BEFORE UPDATE OF hold_released_at ON comment_reports FOR EACH ROW
    EXECUTE FUNCTION report_kept('comment');
CREATE TRIGGER reports_kept BEFORE UPDATE OF hold_released_at ON reports FOR EACH ROW
    EXECUTE FUNCTION report_kept('message');

-- A ban keeps the report it rests on at once, whichever build bans (review
-- 88-1): the previous build's ban has no decision, so nothing holds its
-- report until the backfill gives it one, and either build's purge could
-- delete the evidence first. In the ban's own transaction, under the
-- account's lock the ban holds, the report gets a keep (report_keeps, up to
-- the hold's cap, as KeepReports) and its release time moves to the keep's,
-- which both builds' retention honours. The previous build names no
-- report_kind, so its report is looked for in both tables, as the backfill
-- does: only a report that names the banned account and came before the ban
-- (a client picks report ids). The retention job releases such a keep only
-- once a ban decision made at or after the ban exists (modevents' restrictionWaits).
-- The report rows are locked in the package's order (reports, then
-- comment_reports, each by id), then the keep rows. From this migration's
-- commit on, so no ban of either build is missed while mod_notices runs.
CREATE FUNCTION sanction_kept() RETURNS trigger AS $$
DECLARE
    was text;
    kept timestamptz;
BEGIN
    IF NEW.kind <> 'ban' OR NEW.report_id IS NULL
       OR NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = NEW.account_id AND a.banned_at IS NOT NULL) THEN
        RETURN NULL;
    END IF;
    kept := NEW.at + interval '173 days';  -- HoldLife less the release's 7 days
    was := current_setting('plain.keep_write', true);
    IF NEW.report_kind IS NULL OR NEW.report_kind = 'message' THEN
        PERFORM 1 FROM reports r WHERE r.report_id = NEW.report_id AND NEW.account_id = ANY (r.reported)
            AND r.received_at <= NEW.at ORDER BY r.report_id FOR UPDATE;
        INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until)
        SELECT 'message', r.report_id, r.hold_released_at, kept FROM reports r
        WHERE r.report_id = NEW.report_id AND NEW.account_id = ANY (r.reported) AND r.received_at <= NEW.at
        ON CONFLICT (kind, report_id) DO UPDATE SET kept_until = greatest(report_keeps.kept_until, EXCLUDED.kept_until);
        -- The keep's own write: report_kept passes it unchanged.
        PERFORM set_config('plain.keep_write', 'on', true);
        UPDATE reports r SET hold_released_at = kept
        WHERE r.report_id = NEW.report_id AND NEW.account_id = ANY (r.reported) AND r.received_at <= NEW.at
          AND (r.hold_released_at IS NULL OR r.hold_released_at < kept);
        PERFORM set_config('plain.keep_write', coalesce(was, ''), true);
    END IF;
    IF NEW.report_kind IS NULL OR NEW.report_kind = 'comment' THEN
        PERFORM 1 FROM comment_reports r WHERE r.id = NEW.report_id AND (r.author IS NULL OR r.author = NEW.account_id)
            AND r.created_at <= NEW.at FOR UPDATE;
        INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until)
        SELECT 'comment', r.id, r.hold_released_at, kept FROM comment_reports r
        WHERE r.id = NEW.report_id AND (r.author IS NULL OR r.author = NEW.account_id) AND r.created_at <= NEW.at
        ON CONFLICT (kind, report_id) DO UPDATE SET kept_until = greatest(report_keeps.kept_until, EXCLUDED.kept_until);
        PERFORM set_config('plain.keep_write', 'on', true);
        UPDATE comment_reports r SET hold_released_at = kept
        WHERE r.id = NEW.report_id AND (r.author IS NULL OR r.author = NEW.account_id) AND r.created_at <= NEW.at
          AND (r.hold_released_at IS NULL OR r.hold_released_at < kept);
        PERFORM set_config('plain.keep_write', coalesce(was, ''), true);
    END IF;
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER sanctions_kept AFTER INSERT ON sanctions FOR EACH ROW EXECUTE FUNCTION sanction_kept();

-- A hold or removal keeps the comment's reports at once, as a ban keeps its
-- report (review 96-2): the previous build's has no decision until the
-- backfill, and either build's purge could delete the evidence first. Every
-- write of held or removed to a comment that still has its text (a removal
-- by its author clears it: no evidence), in its own transaction, under the
-- comment's lock: its reports get a keep up to the hold's cap from now, and
-- their release time moves to it. This build's own moves keep the reports
-- their decision rests on (KeepReports, with the decision's time) and mark
-- their write (plain.own_move, comments.setState): they pass. The retention
-- job releases such a keep only once the comment has a decision that is
-- its own (modevents' restrictionWaits). Lock order: the comment, its
-- reports by id, then the keep rows.
CREATE FUNCTION comment_kept() RETURNS trigger AS $$
DECLARE
    was text;
    kept timestamptz;
BEGIN
    IF current_setting('plain.own_move', true) = 'on' THEN
        RETURN NULL;
    END IF;
    kept := now() + interval '173 days';  -- HoldLife less the release's 7 days
    was := current_setting('plain.keep_write', true);
    PERFORM 1 FROM comment_reports r WHERE r.comment_id = NEW.id ORDER BY r.id FOR UPDATE;
    INSERT INTO report_keeps (kind, report_id, prev_released_at, kept_until, waits_since)
    SELECT 'comment', r.id, r.hold_released_at, kept, now() FROM comment_reports r WHERE r.comment_id = NEW.id
    ON CONFLICT (kind, report_id) DO UPDATE SET kept_until = greatest(report_keeps.kept_until, EXCLUDED.kept_until),
        waits_since = EXCLUDED.waits_since;
    PERFORM set_config('plain.keep_write', 'on', true);
    UPDATE comment_reports r SET hold_released_at = kept
    WHERE r.comment_id = NEW.id AND (r.hold_released_at IS NULL OR r.hold_released_at < kept);
    PERFORM set_config('plain.keep_write', coalesce(was, ''), true);
    RETURN NULL;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER comments_kept AFTER UPDATE OF state ON comments FOR EACH ROW
    WHEN (NEW.state IN ('held', 'removed') AND NEW.body IS NOT NULL) EXECUTE FUNCTION comment_kept();
-- The retention job looks a report up by the ban that names it (restrictionWaits).
CREATE INDEX sanctions_report ON sanctions (report_id) WHERE report_id IS NOT NULL;
