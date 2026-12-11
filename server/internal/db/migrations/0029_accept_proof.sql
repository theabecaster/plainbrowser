-- The accept statement of a DM request (docs/messages-protocol.md §10A,
-- docs/messages-api.md §8 "Accept proofs"): the accepting device's signed
-- word, kept on the acceptor's membership and handed to the requester's
-- devices, which check it themselves. Null for accepts made without one
-- (older builds).
--
-- Additive: an older build never reads or writes the columns. Adding nullable
-- columns without a default changes only the catalog (no rewrite, no scan),
-- so the exclusive lock is held for an instant; the wait for it is capped at
-- 3 seconds like 0027 (db.Migrate tries again).
SET LOCAL lock_timeout = '3s';
ALTER TABLE conversation_members
    ADD COLUMN accept_ap  bytea,
    ADD COLUMN accept_sig bytea;
