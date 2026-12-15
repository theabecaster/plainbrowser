-- A sender's replace changes the recipients' Live Activity in place (owner, 2026-12-15): the
-- replaced countdown's channel moves to the new one and its cards get an update, never an end and
-- a start. The server does it only when every phone holding the old card can follow the move.
--
-- devices.activity_in_place: this install's app reads the content state's pointer "k" (b77 on),
-- sent with every PUT /v1/devices/me/push; false for older builds and until the next PUT.
-- countdowns.inherits: the key of the replaced countdown whose channel this one took; its channel
-- pushes then carry "k".
--
-- NUMBER 0046, the next free number after 0045_countdown_conversation_running. The unmerged lane
-- team-friend-design also holds a 0046 (0046_plain_team.sql): whichever merges second renames.
--
-- Additive only: the old build never reads these columns, and both default to "no move".

SET LOCAL lock_timeout = '3s';

ALTER TABLE devices ADD COLUMN activity_in_place boolean NOT NULL DEFAULT false;
ALTER TABLE countdowns ADD COLUMN inherits text;
