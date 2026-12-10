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
-- ban and unban; a column), and SHARE ROW EXCLUSIVE on comments (a trigger:
-- reads go on, writes wait). Nothing else in this transaction. Past 3
-- seconds of waiting for any one lock it rolls back and db.Migrate tries
-- again, as 0018 does; accounts are never locked.
--
-- The comments trigger counts each lifted hold or removal (held or removed
-- to visible, by any build) in comment_lifts, in the restoring transaction,
-- under the comment's row lock. It is here, before any decision exists, so
-- every lift after a decision is counted (modevents.CommentIsCurrent).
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
CREATE TRIGGER reports_rev BEFORE UPDATE ON reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
CREATE TRIGGER comment_reports_rev BEFORE UPDATE ON comment_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
CREATE TRIGGER ai_reports_rev BEFORE UPDATE ON ai_reports FOR EACH ROW
    WHEN (OLD.state IS DISTINCT FROM NEW.state OR OLD.outcome IS DISTINCT FROM NEW.outcome) EXECUTE FUNCTION report_rev();
CREATE TABLE comment_lifts (
    comment_id uuid PRIMARY KEY,
    n          bigint NOT NULL
);
CREATE FUNCTION comment_lifted() RETURNS trigger AS $$
BEGIN
    INSERT INTO comment_lifts (comment_id, n) VALUES (NEW.id, 1)
    ON CONFLICT (comment_id) DO UPDATE SET n = comment_lifts.n + 1;
    RETURN NEW;
END $$ LANGUAGE plpgsql;
CREATE TRIGGER comments_lifted AFTER UPDATE OF state ON comments FOR EACH ROW
    WHEN (OLD.state IN ('held', 'removed') AND NEW.state = 'visible') EXECUTE FUNCTION comment_lifted();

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
