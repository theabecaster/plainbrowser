-- Index running countdowns by conversation so applyCountdown's one-running-
-- countdown-per-chat check (owner, 2026-12-14) does not scan the table;
-- countdowns_sender leads with sender and does not cover a conversation-only
-- lookup.
--
-- NUMBER 0045, the next free number after 0044_tombstone_owner_key (server lane tombstone-key).
--
-- Additive only: the old build never depends on this index.

SET LOCAL lock_timeout = '3s';

CREATE INDEX countdowns_conversation_running ON countdowns (conversation_id) WHERE state = 'running';
