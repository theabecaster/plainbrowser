-- A DM request's control bundles (App Review 1.2, audit A11). While the DM is a request for its
-- recipient, its sender may have one message bundle (request_messages) and at most
-- requestControlMax control bundles that are not a retract (devices/requests.go): the profile that
-- goes with the message, and one more. Before, edits, profiles and the rest were not counted, so a
-- stranger could keep changing what the person asked sees.
--
-- No foreign key, unlike request_messages: the previous build purges a conversation without
-- knowing this table, and a key would make that purge fail during the overlap. The new build
-- deletes the rows with the conversation and with the account.
--
-- Additive only: a new table, which the previous build never reads.

SET LOCAL lock_timeout = '3s';

CREATE TABLE request_controls (
    conversation_id uuid NOT NULL,
    sender          uuid NOT NULL,
    generation      bigint NOT NULL,
    n               integer NOT NULL,
    PRIMARY KEY (conversation_id, sender, generation)
);
