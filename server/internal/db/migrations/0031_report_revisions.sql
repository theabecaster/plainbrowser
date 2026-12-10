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
