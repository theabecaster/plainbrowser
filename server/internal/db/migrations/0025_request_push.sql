-- Friend-request notifications (docs/decisions.md, "Friend-request notifications", 2026-12-07;
-- docs/messages-api.md §8, §13). A request pushes once per (recipient, sender) pair, ever, and an
-- account gets at most a few request pushes a day: request_pushes records each pair that pushed.
-- Additive and safe during the deploy overlap: the old build never reads the table, and a job of
-- kind 'r' it claims is dropped by its recheck (the membership is a request, or it reads 'read'
-- at seq 0), so it never sends one.
SET LOCAL lock_timeout = '5s';

ALTER TABLE push_jobs DROP CONSTRAINT push_jobs_kind_check;
ALTER TABLE push_jobs ADD CONSTRAINT push_jobs_kind_check CHECK (kind IN ('m', 'p', 'c', 'x', 'o', 'r'));

CREATE TABLE request_pushes (
    recipient uuid NOT NULL,
    sender    uuid NOT NULL,
    at        timestamptz NOT NULL,
    PRIMARY KEY (recipient, sender)
);
CREATE INDEX request_pushes_recent ON request_pushes (recipient, at);
CREATE INDEX request_pushes_sender ON request_pushes (sender);

-- A report keeps its pair quiet for good (decisions.md): the reports already stored mark their
-- pairs, at the epoch so no day's cap counts them.
INSERT INTO request_pushes (recipient, sender, at)
SELECT DISTINCT r.reporter, x, 'epoch'::timestamptz FROM reports r, unnest(r.reported) x
WHERE x <> r.reporter
ON CONFLICT (recipient, sender) DO NOTHING;
