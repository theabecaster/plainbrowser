-- The event stream and typing (docs/messages-api.md §6, §10).

-- The typing limit: 1 request per 3 s per device per conversation (wire
-- §15), kept here so it holds across processes. Typing itself is never
-- stored; neither does this need to survive a crash.
CREATE UNLOGGED TABLE typing_marks (
    device_id       uuid NOT NULL,
    conversation_id uuid NOT NULL,
    at              timestamptz NOT NULL,
    PRIMARY KEY (device_id, conversation_id)
);
CREATE INDEX typing_marks_at ON typing_marks (at);
