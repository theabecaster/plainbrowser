-- Countdowns, push-to-start account tag and publisher stamps (docs/research/chat-timer-plan.md §5.3, §13.3, §13.4, §13.5).
--
-- NUMBER 0040, the next free number after 0039_countdowns.
--
-- Additive only: the old build never reads or writes these columns.

SET LOCAL lock_timeout = '3s';

-- The signed-in account's accountTag, opaque to the server, sent with PUT /v1/devices/me/push
-- and copied into every push-to-start's attributes as "a" (§5.3). It goes whenever activity_token
-- goes (sign-out, removal, DELETE push, an APNs 410 on either token, an environment change that
-- clears activity_token, or token takeover by another device).
ALTER TABLE devices ADD COLUMN activity_tag text;

-- The last published content state (e, z) and its monotonic stamp w (§13.4, §13.5 The publisher).
-- All three are NULL until the first publish. Re-publishing the same (e, z) reuses published_w;
-- publishing a different (e, z) takes max(now, published_w + 1).
ALTER TABLE countdowns ADD COLUMN published_e bigint;
ALTER TABLE countdowns ADD COLUMN published_z smallint;
ALTER TABLE countdowns ADD COLUMN published_w bigint;

-- The final end push's monotonic stamp w for a detached channel whose countdown row was deleted
-- (account deletion, expiry sweep), computed before the countdown row goes so runCountdownPurge
-- and any retry of it never regress below the last published w (§13.4, §13.5).
ALTER TABLE countdown_channels ADD COLUMN final_w bigint;
