-- Reports of an AI summary (Summarize Page, Browse for Me; docs/privacy.md,
-- "Reporting a summary"). Anonymous: no account, no device, no address. The
-- row holds only what the person saw on the Report sheet before Send. Kept
-- 90 days (the daily expire_ai_reports job). Additive: no older build writes it.
CREATE TABLE ai_reports (
    report_id   uuid PRIMARY KEY,
    feature     text NOT NULL CHECK (feature IN ('summarize', 'browse')),
    reason      smallint NOT NULL CHECK (reason BETWEEN 1 AND 4),
    answer      text NOT NULL,
    page_url    text,
    query       text,
    sources     text[],
    model       text NOT NULL,
    platform    text NOT NULL,
    created_at  bigint NOT NULL,   -- the device's clock, Unix seconds, as sent
    received_at timestamptz NOT NULL,
    state       text NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'closed')),
    outcome     text,
    closed_at   timestamptz
);
CREATE INDEX ai_reports_open ON ai_reports (received_at) WHERE state = 'open';
CREATE INDEX ai_reports_received ON ai_reports (received_at);
