-- An id a decision, a hold or a keep still names is never taken by a new
-- comment or report, whichever build writes it (review 51): the previous
-- build checks only its own tables, so during the deploy overlap it could
-- give an expired comment's or a purged report's id to a new row, which the
-- old decision, its appeal and the operator's commands would then act on.
-- The refusal is the unique violation each handler already answers as a
-- reused id (409), named by the constraint it checks.
--
-- Its own migration, after mod_notices, so its locks are held only for
-- these few statements, until it commits, never through that backfill:
-- SHARE ROW EXCLUSIVE on comments, comment_reports and reports (reads go
-- on, writes wait), in that order, and no row lock. Past 3 seconds of
-- waiting for any one lock it rolls back and db.Migrate tries again, as
-- 0031 does. Between mod_notices' commit and this one's (a moment), the
-- previous build's check is the only one, as before.
SET LOCAL lock_timeout = '3s';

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
