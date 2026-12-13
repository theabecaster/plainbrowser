-- Countdowns, push-to-start account tag (docs/research/chat-timer-plan.md §5.3, §13.3, §13.5).
--
-- NUMBER 0040, the next free number after 0039_countdowns.
--
-- Additive only: the old build never reads or writes this column.

SET LOCAL lock_timeout = '3s';

-- The signed-in account's accountTag, opaque to the server, sent with PUT /v1/devices/me/push
-- and copied into every push-to-start's attributes as "a" (§5.3). It goes whenever activity_token
-- goes (sign-out, removal, DELETE push, an APNs 410 on either token, an environment change that
-- clears activity_token, or token takeover by another device).
ALTER TABLE devices ADD COLUMN activity_tag text;
