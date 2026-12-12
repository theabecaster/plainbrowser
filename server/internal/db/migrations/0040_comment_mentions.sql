-- Site Comments mentions of friends (docs/research/comment-mentions-design.md
-- §1.1). PROVISIONAL number (0040 after reset-extra 0037, countdowns 0038 and the reinstall hotfix 0039): the lead sets it by landing order at merge.
--
-- A comment's words hold "@handle"; this row says that those words, at
-- [s, s + l) in UTF-16 code units of the body, mention the account, and
-- holds the name the writer's phone showed (NULL: the handle is shown).
-- No foreign key to accounts (0011's lock order): Delete Account, a block
-- and Remove My Name delete the rows themselves.
CREATE TABLE comment_mentions (
    comment_id uuid NOT NULL REFERENCES comments (id) ON DELETE CASCADE,
    account_id uuid NOT NULL,
    s          integer NOT NULL CHECK (s >= 0),
    l          integer NOT NULL CHECK (l >= 2),
    name       text,
    PRIMARY KEY (comment_id, account_id)
);
CREATE INDEX comment_mentions_account ON comment_mentions (account_id);

-- A report's snapshot of the reported comment's mentions (account, handle,
-- range, name), so a spoofed name keeps the account it targeted after the
-- row goes. Kept with the report.
ALTER TABLE comment_reports ADD COLUMN mentions_copy jsonb;
