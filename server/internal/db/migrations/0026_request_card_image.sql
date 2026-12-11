-- A DM request's one message may carry its link card's picture (owner,
-- 2026-12-07; docs/messages-api.md §8, §9): the request generation a
-- card_image reserve belongs to, one per sender and generation. Additive:
-- NULL for every other attachment, and an older build never writes it.
ALTER TABLE attachments ADD COLUMN request_generation bigint;
CREATE UNIQUE INDEX attachments_request_card ON attachments (conversation_id, account_id, request_generation)
    WHERE request_generation IS NOT NULL;
