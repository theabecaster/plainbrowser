-- A report's revision (docs/research/mod-notices-design.md §15): it rises
-- whenever the report's state or outcome changes, by any build (the
-- trigger also counts the previous build's closes during the deploy
-- overlap). `reports close --rev` must name it, so a delayed close never
-- overwrites a newer one.
--
-- Its own migration, so its ACCESS EXCLUSIVE locks on the three report
-- tables are held only for these few statements: a NOT NULL column with a
-- constant default (no table rewrite) and a trigger each. Nothing else in
-- this transaction. Past 3 seconds of waiting for a lock it rolls back and
-- db.Migrate tries again, as 0018 does; accounts and comments are never
-- locked. sanctions (small, written only by ban and unban) gets a column
-- the same way.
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
