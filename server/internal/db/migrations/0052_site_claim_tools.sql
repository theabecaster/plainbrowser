-- Site claims, the owner's tools (docs/research/site-claim-design.md §3, §5.2):
-- Hide, Off and Slow, Pin, and the site's name in a claim's push.

-- comments and push_jobs are busy: a wait for a lock is capped, and the
-- migration tried again (migrate.go).
SET LOCAL lock_timeout = '3s';

-- What the holder set. It applies only while the claim holds the host and
-- its settings' clock runs, so a claim that ends undoes it with no write.
-- pinned_at is the pinned comment's created_at: an id its author deletes and
-- posts again is another comment, and is not pinned.
ALTER TABLE site_claims ADD COLUMN owner_mode text CHECK (owner_mode IN ('slow', 'off')),
                        ADD COLUMN pinned     uuid,
                        ADD COLUMN pinned_at  timestamptz;

-- A comment a holder hid. The comment's own row never changes. A row of an
-- ended claim means nothing (every query names the claim that holds the
-- host now); the daily sweep deletes it.
CREATE TABLE site_claim_hides (
    comment_id uuid PRIMARY KEY REFERENCES comments (id) ON DELETE CASCADE,
    claim_id   uuid NOT NULL,
    root_id    uuid,                  -- a reply's top-level comment; NULL: it is one itself
    at         timestamptz NOT NULL
);
CREATE INDEX site_claim_hides_claim ON site_claim_hides (claim_id, root_id);

-- The site a claim's push is about: a tap opens its comments.
ALTER TABLE push_jobs ADD COLUMN site text;
