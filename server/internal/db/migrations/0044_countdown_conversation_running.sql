-- Index running countdowns by conversation so applyCountdown's one-running-
-- countdown-per-chat check (owner, 2026-12-14) does not scan the table;
-- countdowns_sender leads with sender and does not cover a conversation-only
-- lookup.
--
-- NUMBER 0044, the next free number after 0043_countdown_end_tuple.
--
-- Additive only: the old build never depends on this index.

SET LOCAL lock_timeout = '3s';

CREATE INDEX countdowns_conversation_running ON countdowns (conversation_id) WHERE state = 'running';
