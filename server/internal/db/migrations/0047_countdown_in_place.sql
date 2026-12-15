-- A sender's replace changes the recipients' Live Activity in place (owner, 2026-12-15): the
-- replaced countdown's channel moves to the new one and its cards get an update, never an end and
-- a start. The server does it only when every phone holding the old card can follow the move.
--
-- devices.activity_in_place: this install's app reads the content state's pointer "k" (b77 on),
-- sent with every PUT /v1/devices/me/push; false for older builds and until the next PUT.
-- countdowns.inherits: the key of the replaced countdown whose channel this one took; its channel
-- pushes then carry "k".
--
-- NUMBER 0047: 0046 is held by the unmerged lane team-friend-design (0046_plain_team.sql), and the
-- migration loader refuses gaps, so this one lands after it. Should this lane merge first, it is
-- renamed to 0046.
--
-- Additive only: the old build never reads these columns, and both default to "no move".

SET LOCAL lock_timeout = '3s';

ALTER TABLE devices ADD COLUMN activity_in_place boolean NOT NULL DEFAULT false;
ALTER TABLE countdowns ADD COLUMN inherits text;
