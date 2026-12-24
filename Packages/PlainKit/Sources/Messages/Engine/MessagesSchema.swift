import Foundation

// Generated from docs/messages-storage.md §5 "Tables" (the block is copied byte for byte; a test
// compares the two). Migration `m1.initial`.
enum MessagesSchema {
    static let initial = """
CREATE TABLE account (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  account_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  device_key_hash BLOB NOT NULL,
  self_contact_id INTEGER NOT NULL,
  handle TEXT NOT NULL,
  member_number INTEGER,
  read_receipts INTEGER NOT NULL DEFAULT 1,
  device_list_version INTEGER NOT NULL DEFAULT 0,
  queue_committed INTEGER NOT NULL DEFAULT 0,
  queue_acked INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);

CREATE TABLE contact (
  id INTEGER PRIMARY KEY,
  account_id TEXT NOT NULL UNIQUE,
  handle TEXT,
  display_name TEXT,
  avatar_attachment_id INTEGER,
  account_key BLOB,
  key_state INTEGER NOT NULL DEFAULT 0,
  device_list_version INTEGER NOT NULL DEFAULT 0,
  device_list BLOB,
  candidate_list BLOB,
  candidate_q INTEGER,
  state INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE contact_list (
  contact_id INTEGER NOT NULL REFERENCES contact(id) ON DELETE CASCADE,
  list_hash BLOB NOT NULL,
  version INTEGER NOT NULL,
  list BLOB NOT NULL,
  current_chain INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (contact_id, list_hash)
) WITHOUT ROWID;

CREATE TABLE contact_device (
  contact_id INTEGER NOT NULL REFERENCES contact(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  signing_key BLOB NOT NULL,
  added_in INTEGER NOT NULL,
  removed INTEGER NOT NULL DEFAULT 0,
  removed_at_q INTEGER,
  removal_learned_at INTEGER,
  PRIMARY KEY (contact_id, device_id)
) WITHOUT ROWID;

CREATE TABLE peer_prekey (
  contact_id INTEGER NOT NULL,
  device_id TEXT NOT NULL,
  not_before INTEGER NOT NULL,
  not_after INTEGER NOT NULL,
  prekey_id BLOB NOT NULL,
  signed_prekey BLOB NOT NULL,
  fetched_at INTEGER NOT NULL,
  PRIMARY KEY (contact_id, device_id, not_before),
  FOREIGN KEY (contact_id, device_id) REFERENCES contact_device(contact_id, device_id) ON DELETE CASCADE
) WITHOUT ROWID;

CREATE TABLE own_prekey (
  prekey_id BLOB PRIMARY KEY NOT NULL,
  public_key BLOB NOT NULL,
  not_before INTEGER NOT NULL,
  not_after INTEGER NOT NULL,
  state INTEGER NOT NULL,
  retired_at INTEGER,
  watermark INTEGER,
  delete_by INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE conversation (
  id INTEGER PRIMARY KEY,
  server_id TEXT NOT NULL UNIQUE,
  kind INTEGER NOT NULL,
  state INTEGER NOT NULL,
  title TEXT,
  avatar_attachment_id INTEGER,
  membership_version INTEGER NOT NULL DEFAULT 0,
  send_version INTEGER NOT NULL DEFAULT 0,
  ingest_seq INTEGER NOT NULL DEFAULT 0,
  request_generation INTEGER,
  last_seq INTEGER NOT NULL DEFAULT 0,
  read_seq INTEGER NOT NULL DEFAULT 0,
  read_seq_sent INTEGER NOT NULL DEFAULT 0,
  cleared_seq INTEGER NOT NULL DEFAULT 0,
  unread_count INTEGER NOT NULL DEFAULT 0,
  unread_badge INTEGER NOT NULL DEFAULT 0,
  unread_pings INTEGER NOT NULL DEFAULT 0,
  summary_unread INTEGER NOT NULL DEFAULT 0,
  summary_last_seq INTEGER NOT NULL DEFAULT 0,
  marked_unread INTEGER NOT NULL DEFAULT 0,
  pin_order INTEGER,
  muted_until INTEGER,
  last_activity_at INTEGER NOT NULL,
  preview_message_id INTEGER,
  push_ref TEXT,
  created_at INTEGER NOT NULL
);
CREATE INDEX conversation_on_list ON conversation(state, last_activity_at);
CREATE UNIQUE INDEX conversation_on_pin ON conversation(pin_order) WHERE pin_order IS NOT NULL;

CREATE TABLE member (
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  contact_id INTEGER NOT NULL REFERENCES contact(id),
  joined_version INTEGER NOT NULL,
  left_version INTEGER,
  role INTEGER NOT NULL DEFAULT 0,
  delivered_seq INTEGER NOT NULL DEFAULT 0,
  read_seq INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (conversation_id, contact_id, joined_version)
) WITHOUT ROWID;
CREATE INDEX member_on_contact ON member(contact_id);

CREATE TABLE membership_change (
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  version INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  received INTEGER NOT NULL DEFAULT 1,
  actor_id INTEGER NOT NULL REFERENCES contact(id),
  commit_hash BLOB NOT NULL,
  change BLOB NOT NULL,
  PRIMARY KEY (conversation_id, version, seq)
) WITHOUT ROWID;

CREATE TABLE message (
  id INTEGER PRIMARY KEY,
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  author_id INTEGER NOT NULL REFERENCES contact(id),
  client_id BLOB NOT NULL,
  seq INTEGER,
  sort_key INTEGER NOT NULL,
  membership_version INTEGER NOT NULL,
  sent_at INTEGER NOT NULL,
  server_at INTEGER,
  kind INTEGER NOT NULL,
  state INTEGER NOT NULL,
  body TEXT,
  card_url TEXT,
  card_title TEXT,
  card_caption TEXT,
  card_author TEXT,
  card_data BLOB,
  reply_to_id INTEGER REFERENCES message(id) ON DELETE SET NULL,
  reply_to_author_id INTEGER,
  reply_to_client_id BLOB,
  notify INTEGER NOT NULL DEFAULT 0,
  mentions_me INTEGER NOT NULL DEFAULT 0,
  counted INTEGER NOT NULL DEFAULT 0,
  edit_count INTEGER NOT NULL DEFAULT 0,
  edited_at INTEGER,
  last_effect_seq INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX message_on_client ON message(conversation_id, author_id, client_id);
CREATE INDEX message_on_conversation_sort ON message(conversation_id, sort_key);
CREATE INDEX message_on_mentions ON message(conversation_id, sort_key) WHERE mentions_me = 1;
CREATE INDEX message_on_reply_to ON message(reply_to_id) WHERE reply_to_id IS NOT NULL;

CREATE TABLE message_evidence (
  id INTEGER PRIMARY KEY,
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL,
  author_device TEXT NOT NULL,
  evidence BLOB NOT NULL,
  keep_until INTEGER NOT NULL
);
CREATE INDEX message_evidence_on_message ON message_evidence(message_id, seq);
CREATE INDEX message_evidence_on_keep ON message_evidence(keep_until);

CREATE TABLE message_edit (
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  edit_index INTEGER NOT NULL,
  body TEXT,
  card_url TEXT,
  card_title TEXT,
  card_caption TEXT,
  card_author TEXT,
  card_data BLOB,
  edited_at INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  PRIMARY KEY (message_id, edit_index)
) WITHOUT ROWID;

CREATE TABLE reaction (
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  reactor_id INTEGER NOT NULL REFERENCES contact(id),
  emoji TEXT,
  client_id BLOB NOT NULL,
  seq INTEGER NOT NULL,
  sent_at INTEGER NOT NULL,
  PRIMARY KEY (message_id, reactor_id)
) WITHOUT ROWID;

CREATE TABLE pending_effect (
  id INTEGER PRIMARY KEY,
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  target_author_id INTEGER NOT NULL,
  target_client_id BLOB NOT NULL,
  seq INTEGER NOT NULL,
  sent_at INTEGER NOT NULL,
  effect BLOB NOT NULL
);
CREATE INDEX pending_effect_on_target ON pending_effect(conversation_id, target_author_id, target_client_id);
CREATE INDEX pending_effect_on_sent ON pending_effect(sent_at);

CREATE TABLE draft (
  conversation_id INTEGER PRIMARY KEY REFERENCES conversation(id) ON DELETE CASCADE,
  body TEXT NOT NULL,
  reply_to_id INTEGER REFERENCES message(id) ON DELETE SET NULL,
  attachments BLOB,
  updated_at INTEGER NOT NULL
);
CREATE INDEX draft_on_reply_to ON draft(reply_to_id) WHERE reply_to_id IS NOT NULL;

CREATE TABLE attachment (
  id INTEGER PRIMARY KEY,
  message_id INTEGER REFERENCES message(id) ON DELETE CASCADE,
  server_id TEXT,
  position INTEGER NOT NULL DEFAULT 0,
  kind INTEGER NOT NULL,
  direction INTEGER NOT NULL,
  byte_size INTEGER NOT NULL,
  sha256 BLOB,
  key BLOB,
  mime TEXT,
  width INTEGER,
  height INTEGER,
  duration_ms INTEGER,
  state INTEGER NOT NULL,
  file_name TEXT,
  expires_at INTEGER,
  attempts INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);
CREATE INDEX attachment_on_message ON attachment(message_id);
CREATE INDEX attachment_on_server ON attachment(server_id) WHERE server_id IS NOT NULL;
CREATE INDEX attachment_on_open ON attachment(state, expires_at) WHERE state IN (0, 1, 3, 10, 11, 12);

CREATE TABLE outbox (
  id INTEGER PRIMARY KEY,
  client_id BLOB NOT NULL UNIQUE,
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  message_id INTEGER REFERENCES message(id) ON DELETE CASCADE,
  kind INTEGER NOT NULL,
  content BLOB NOT NULL,
  membership_version INTEGER,
  bundle BLOB,
  bundle_hash BLOB,
  state INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  next_attempt_at INTEGER NOT NULL,
  last_error TEXT,
  source INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL
);
CREATE INDEX outbox_on_due ON outbox(state, next_attempt_at);
CREATE INDEX outbox_on_conversation ON outbox(conversation_id, id);
CREATE INDEX outbox_on_message ON outbox(message_id) WHERE message_id IS NOT NULL;

CREATE TABLE replay (
  sender_account TEXT NOT NULL,
  sender_device TEXT NOT NULL,
  client_id BLOB NOT NULL,
  sent_at INTEGER NOT NULL,
  PRIMARY KEY (sender_account, sender_device, client_id)
) WITHOUT ROWID;
CREATE INDEX replay_on_sent ON replay(sent_at);

CREATE TABLE held_envelope (
  id INTEGER PRIMARY KEY,
  queue_number INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  conversation_server_id TEXT NOT NULL,
  sender_account TEXT NOT NULL,
  sender_device TEXT NOT NULL,
  client_id BLOB NOT NULL,
  reason INTEGER NOT NULL,
  plaintext BLOB NOT NULL,
  received_at INTEGER NOT NULL
);
CREATE INDEX held_envelope_on_sender ON held_envelope(sender_account);
CREATE INDEX held_envelope_on_received ON held_envelope(received_at);

CREATE TABLE receive_failure (
  conversation_server_id TEXT NOT NULL,
  sender_account TEXT NOT NULL,
  sender_device TEXT NOT NULL,
  client_id BLOB NOT NULL,
  result INTEGER NOT NULL,
  message_id INTEGER REFERENCES message(id) ON DELETE SET NULL,
  at INTEGER NOT NULL,
  resend_requests INTEGER NOT NULL DEFAULT 0,
  last_request_at INTEGER,
  PRIMARY KEY (conversation_server_id, sender_account, sender_device, client_id)
) WITHOUT ROWID;
CREATE INDEX receive_failure_on_at ON receive_failure(at);
CREATE INDEX receive_failure_on_message ON receive_failure(message_id) WHERE message_id IS NOT NULL;

CREATE TABLE sent_record (
  client_id BLOB PRIMARY KEY NOT NULL,
  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
  target_client_id BLOB,
  header BLOB NOT NULL,
  body BLOB NOT NULL,
  sent_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX sent_record_on_sent ON sent_record(sent_at);
CREATE INDEX sent_record_on_conversation ON sent_record(conversation_id);

CREATE TABLE sent_audience (
  client_id BLOB NOT NULL REFERENCES sent_record(client_id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  answers INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (client_id, device_id)
) WITHOUT ROWID;

CREATE TABLE report_outbox (
  report_id BLOB PRIMARY KEY NOT NULL,
  request BLOB NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  next_attempt_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE pending_rebind (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  device_id TEXT NOT NULL,
  device_key_hash BLOB NOT NULL,
  idempotency_key BLOB NOT NULL,
  request BLOB NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE queue_hold (
  queue_number INTEGER NOT NULL,
  attachment_id INTEGER NOT NULL REFERENCES attachment(id) ON DELETE CASCADE,
  since INTEGER NOT NULL,
  PRIMARY KEY (queue_number, attachment_id)
) WITHOUT ROWID;
CREATE INDEX queue_hold_on_attachment ON queue_hold(attachment_id);

CREATE TABLE block (
  account_id TEXT PRIMARY KEY NOT NULL,
  blocked_at INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE trust_state (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  generation INTEGER NOT NULL
);
INSERT INTO trust_state (id, generation) VALUES (1, 0);

CREATE VIRTUAL TABLE message_search USING fts5(
  body, card_title, card_caption, card_author,
  content='message', content_rowid='id',
  tokenize='unicode61 remove_diacritics 2', prefix='1 2 3'
);
INSERT INTO message_search(message_search, rank) VALUES('secure-delete', 1);

CREATE TRIGGER message_search_ai AFTER INSERT ON message BEGIN
  INSERT INTO message_search(rowid, body, card_title, card_caption, card_author)
  VALUES (new.id, new.body, new.card_title, new.card_caption, new.card_author);
END;
CREATE TRIGGER message_search_ad AFTER DELETE ON message BEGIN
  INSERT INTO message_search(message_search, rowid, body, card_title, card_caption, card_author)
  VALUES ('delete', old.id, old.body, old.card_title, old.card_caption, old.card_author);
END;
CREATE TRIGGER message_search_au AFTER UPDATE OF body, card_title, card_caption, card_author ON message BEGIN
  INSERT INTO message_search(message_search, rowid, body, card_title, card_caption, card_author)
  VALUES ('delete', old.id, old.body, old.card_title, old.card_caption, old.card_author);
  INSERT INTO message_search(rowid, body, card_title, card_caption, card_author)
  VALUES (new.id, new.body, new.card_title, new.card_caption, new.card_author);
END;

CREATE TRIGGER trust_account_au AFTER UPDATE OF account_id, device_id, handle ON account BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_ai AFTER INSERT ON contact BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_au AFTER UPDATE ON contact BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_ad AFTER DELETE ON contact BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_device_ai AFTER INSERT ON contact_device BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_device_au AFTER UPDATE ON contact_device BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_contact_device_ad AFTER DELETE ON contact_device BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_member_ai AFTER INSERT ON member BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_member_au AFTER UPDATE ON member BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_member_ad AFTER DELETE ON member BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_conversation_ai AFTER INSERT ON conversation BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_conversation_au AFTER UPDATE OF kind, state, title, avatar_attachment_id, membership_version, muted_until, push_ref ON conversation BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
CREATE TRIGGER trust_conversation_ad AFTER DELETE ON conversation BEGIN
  UPDATE trust_state SET generation = generation + 1 WHERE id = 1;
END;
"""

    /// High-impact lookup indexes for unresolved replies, conversation/seq queries, client_id
    /// lookups, reactions, and card URL lookups (migration `perf_message_indexes`).
    static let perfMessageIndexes = """
CREATE INDEX IF NOT EXISTS message_on_unresolved_reply ON message(conversation_id, reply_to_author_id, reply_to_client_id) WHERE reply_to_id IS NULL AND reply_to_client_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS message_on_conversation_author_seq ON message(conversation_id, author_id, seq);
CREATE INDEX IF NOT EXISTS message_on_conversation_seq ON message(conversation_id, seq);
CREATE INDEX IF NOT EXISTS message_on_conversation_client ON message(conversation_id, client_id);
CREATE INDEX IF NOT EXISTS reaction_on_client_id ON reaction(client_id);
CREATE INDEX IF NOT EXISTS message_on_card_url ON message(card_url) WHERE kind = 2 AND card_url IS NOT NULL;
"""
}
