# Messages: storage contract

What the app's `messages.sqlite` stores, how it is written and read, and what it needs from
Plain's own SQLite layer (`PlainSQLite`).

## 1. Purpose

- One database file per signed-in iPhone holds every conversation, decrypted, plus the state
  that makes delivery exactly-once: the queue cursor, replay records, the outbox.
- It is written by one process (the app) through one writer connection, in batches, never on
  the main thread.
- It is built on `PlainSQLite`'s API (`DatabasePool`, `Database`, `Migrator`, `StoredRecord`).
- Every MUST below is checked by a test named in section 14, or by a device proof.

## 2. Depends on

| # | Spec | Assumption |
|---|---|---|
| D1 | protocol | Client message ids are UUIDv7 (16 bytes). Account, device and conversation ids are opaque server strings. |
| D2 | protocol | An `edit` has a mode (protocol §9): `text` carries the new text; `card_data` fills a card that was sent with only its address, once, is not counted toward the 5 edits and shows no "Edited". |
| D3 | protocol | One reaction per person per message; a new one replaces the old; `remove: true` clears it. |
| D4 | protocol | A `receipt` names client ids (protocol §9). Storage keeps positions, not per-message rows: `member.delivered_seq` and `read_seq` become the highest `seq` among the named messages. In a group `read_seq` is each member's read position: a group `read`'s own `seq`, or the highest `seq` among the account's messages a `read` without one names, or a message the member wrote. The account's own member row keeps the last position it sent. `delivered_seq` stays unused. |
| D5 | protocol | The trust snapshot's byte format and fail-closed rules. This spec owns only where it lives, how it is written and its protection. |
| D6 | protocol, moderation | A report item is the decrypted header `H`, the body and the sender's signature as received (protocol §12). Storage keeps them as the `evidence` blob per received message for 30 days. An answer of Plain Team is no message: its envelope sits beside it in the help log file, for the same 30 days. |
| D7 | wire | A send's answer carries the conversation `seq`. A refused send (stale membership, stale prekey, changed device list) records nothing on the server, so the same client id may be resealed. A client id reused with a different bundle hash gets a distinct refusal, `id_reused`. |
| D8 | wire | Each queue entry carries its queue number and the server's time. A page tells the client when the queue is drained. |
| D9 | wire | Read positions are sent to the server by their own request, not as envelopes. |
| D10 | notifications, wire | Which messages count in the badge (`counted`), and the per-device `push_ref`. `GET /v1/unread` returns `{badge, conversations: [{id, unread, pings, read_seq, last_seq}]}` (wire §7); `last_seq` is the highest `seq` the summary counted. The event stream tells a device when another device of the account moved a read position. |
| D12 | SQLite layer | `DatabasePool(path:label:prepare:)`, `read`, `write`, `writeWithoutTransaction`, `bootstrapWrite`, `observe(tracking:)`, `afterNextTransaction`, `releaseMemory`, `close`, `Migrator`, `DatabaseError.resultCode`. |
| D13 | wire, protocol | `finalize` returns the object's deletion time `expires_at`; the sender puts it in the sealed attachment reference; a download answer repeats it. The unsend window is checked on the sender timestamps of the unsend and its target. The server's duplicate key for a send is (sender account, sender device, client id), so `id_reused` proves that a bundle from this device with this id was committed, self copy included. |
| D14 | auth | The session token and its expiry live in the Keychain (`Session`); the database stores no session metadata. Sign Out revokes the token on the server. |
| D15 | auth | A repeat of Delete Account with the token that asked answers `200` once the account is deleted, for 35 days (auth §8). `session_invalid` means the deletion is not confirmed (this token did not delete the account; another device or Apple may have): the owner signs in to the same account once to finish, and when that is not possible the attempt ends unconfirmed (S11.6). |
| D16 | protocol, auth | A device id lives as long as its bound session. After any sign-in the session is unbound and the phone enrolls as a new device, dropping its old entry in the same signed list (protocol §5 "Returning"). |
| D17 | protocol | The results of opening an entry (`undecryptable`, `malformed`, `forged`, `stale`, `duplicate`, `unverified`, `held`, `not_member`, `membership_fork`) and what each stores (protocol §8, §11); list chains, commit chains, removal positions and resend records are the protocol's, stored in the "Protocol state" tables below. |

## 3. Files, locations and protection

| File | Location | Writer | Readers | Data protection | Device backup |
|---|---|---|---|---|---|
| `messages.sqlite`, `-wal`, `-shm` | `Library/Application Support/Messages/` | app | app | `completeUntilFirstUserAuthentication` | included |
| Stored attachments | `Library/Application Support/Messages/Attachments/<2 hex>/<name>` | app | app | same | included |
| Objects on their way down (sealed, S12.6) | `Library/Application Support/Messages/Attachments/Incoming/` | app | app | same | excluded |
| Objects on their way up in parts (sealed, S12.7) | `Library/Application Support/Messages/Attachments/Sending/` | app | app | same | excluded |
| Outgoing originals | `Library/Application Support/Messages/Outgoing/` | app | app | same | excluded |
| Thumbnails and decoded caches | `Library/Caches/Messages/` | app | app | same | excluded (system) |
| Trust snapshot | App Group `Messages/trust.snapshot` | app | both extensions | same | excluded |
| Snapshot avatars | App Group `Messages/avatars/<SHA-256 hex>` (each at most 64 KiB, protocol §14) | app | both extensions | same | excluded |
| Session state | App Group `Messages/session` (S11.6); the token's lock file `auth.lock` beside it (auth §7.6). Both are created once and never deleted, so a lock is always taken on the same file | app | both extensions | same | excluded |
| Handoff records | App Group `Messages/Handoff/<client id>/`, each with its `lock` file | Share extension, then the app | app | same | excluded |
| Deletion marker | `Library/Application Support/Messages.deleting` | app | app | same | excluded |

Rules:

- **S3.1** The database, its WAL and SHM, and attachments MUST NOT be in the App Group (snapshot
  avatars are small copies made for the extensions, not attachments). The
  extensions cannot open the app's container, so a second writer is impossible by construction.
- **S3.2** Every file above MUST carry `completeUntilFirstUserAuthentication` (checked on device
  with `FileAttributeKey.protectionKey` for all three database files after open, after a
  checkpoint and after relaunch). Why not `complete`: the app keeps working for seconds after the
  phone locks (an open stream, a background task finishing a batch); with `complete`, open SQLite
  files lose their key about 10 s after lock and a write in flight fails with an I/O error that
  can leave the connection unusable. 
- **S3.3** Excluded rows of the table MUST have `isExcludedFromBackup` set on their directory.
  The trust snapshot and handoff records are bound to this device's keys; restored onto another
  phone they would resend with a new device id (duplicates) or show stale trust.
- **S3.4** `Messages` is one per app, not per Plain profile. Plain Dev and Plain are different
  bundle ids and so have different containers and App Groups.
- **S3.5** In `-PlainTestMessages` runs, every path above comes from `TestIsolation.folder` (as
  `AppGroup.containerURL` does today); a test never opens the real files.
- **S3.6** Clear History and Data does not touch any file above. Plain's iCloud sync
  never reads them.
- **S3.7 Durable rename.** Wherever this spec says a file or directory is published by rename,
  the steps are: write it under a temporary name, `fsync` every file written, `fsync` the
  temporary directory when one was built, rename, then `fsync` the parent directory. Only after
  the last `fsync` may anything depend on it (a POST, a database commit that references it, the
  deletion of its source, a migration).

## 4. Connections and the one writer

- **S4.1** `MessagesDatabase` lives in the `Storage` module, imports `Foundation` and
  `PlainSQLite` only, never UIKit or WebKit. The `Messages` engine target owns the single
  instance; no UI code holds it.
- **S4.2** It opens `messages.sqlite` with `DatabasePool(path:label: "Plain.Messages", prepare:)`:
  WAL, one writer, readers opened lazily. Messages wants at most 2 readers; the
  layer takes no count, so the pool may open up to its fixed 5, which costs memory only when 5 reads
  overlap.
- **S4.3** `prepare` runs on every connection: `PRAGMA secure_delete = ON`. After the pool is
  built, `bootstrapWrite` runs `PRAGMA synchronous = FULL` on the writer (the pool's own
  setup sets `NORMAL` after `prepare`). A test reads both pragmas back on the writer after open.
  - Why `FULL`: once the app acknowledges, the server deletes the envelope; a commit lost to an
    OS crash after the acknowledgement is a message lost for good. `NORMAL` in WAL mode can lose
    the last commits on an OS crash; `FULL` syncs the WAL at each commit. Cost: one `fsync` per
    write transaction, which batching keeps rare (S6.2).
  - Why `secure_delete = ON`: unsend and conversation delete must remove the text from the file
    (S10.4). `FAST` leaves freed pages unscrubbed.
- **S4.4** The database is not opened at launch. It opens when Messages first needs it after the
  first frame and once idle, or on the first tap on the Messages chip, whichever is first, on a
  background task (`bootstrapWrite` blocks one global-executor thread, as `AppDatabase.open`
  does). Signed out, it is never opened.
- **S4.5** One writer process: only the app opens this file. One writer connection: only
  `MessagesDatabase` opens a pool on this path, once per process (debug assert). The
  extensions never link `MessagesDatabase`: `scripts/lib/check-isolation.zsh` fails the build if a
  file under `PlainShare/` or `PlainNotifications/` names it.
- **S4.6** The main thread never runs a statement on this file. Every `MessagesDatabase` entry
  point is `async` and, in debug builds, asserts `dispatchPrecondition(.notOnQueue(.main))` itself
  (the layer's own assertion is planned for step 2, design §10 P1).
- **S4.7** `releaseMemory()` is called for this pool wherever the app calls it for `AppDatabase`
  (memory warning, background).

## 5. Schema, migration `m1.initial`

### Value encoding

| Value | Stored as | Why |
|---|---|---|
| Client message ids (UUIDv7) | BLOB, 16 bytes, RFC 9562 byte order | 16 bytes against 36 for text; measured 9 MB smaller per 100k messages, in the row and the unique index |
| Server ids (account, device, conversation, attachment) | TEXT, exactly as the wire spells them | Few rows; no conversion |
| Times | INTEGER, milliseconds since 1970 UTC | Exact, compact, compared as numbers. Not the layer's `Date` text format: that format exists for GRDB file compatibility, which a new file does not need |
| Booleans | INTEGER 0 or 1 | |
| Enums | INTEGER raw values, listed below; never renumbered | |
| Keys, signatures, hashes | BLOB | |
| Local references | INTEGER rowids (`conversation.id`, `contact.id`, `message.id`) | Small index keys; server ids appear once, in their own row |

### Tables

```sql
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
```

### Enumerations

| Column | Values |
|---|---|
| `contact.state` | 0 known (seen in a request or group), 1 accepted, 2 blocked, 3 deleted account (messages kept, protocol §10) |
| `contact.key_state` | 0 `tofu`, 1 `verified`, 2 `changed` (protocol §5, §6) |
| `own_prekey.state` | 0 active, 1 retired by the server (its `watermark` set), 2 private key deleted, 3 pending: signed and stored, not yet taken by the server (engine migration `m4.pending_prekeys` adds `signed_pk` and `signed_sig`, the bytes it is sent with; they stay once it is taken, to ask again for long keeping), 4 replacing: as 3, beside the key it is to replace (`m31.long-keeping` adds `taken_at`, the server's time when it took the key); protocol §7 rule 1 |
| `held_envelope.reason` | 0 `unverified` (pending), 1 `held` (contact `changed`), 2 behind a `held_commit` of its conversation (`m4.trust`), 3 its conversation is not here, 4 no room was left: its header and signature alone. It follows what the row waits for now |
| `receive_failure.result` | 0 `undecryptable`, 1 `malformed`, 2 `forged`, 3 `stale`, 4 `not_member`, 5 `membership_fork` |
| `conversation.kind` | 0 direct, 1 group |
| `conversation.state` | 0 active, 1 request, 2 left, 3 deleted (a tombstone: `cleared_seq` and replay keys keep old messages from returning, R4), 4 unverifiable ("Can't verify this group.", protocol §10: nothing more is accepted or sent) |
| `member.role` | 0 member, 1 admin |
| `message.kind` | 0 text, 1 media, 2 card, 3 system (a group's new name or photo, written when its `group_meta` applies, in `card_data` as `{"renamed": …}` or `{"photo": …}`; joins and leaves are read from `membership_change` and not stored as rows; system rows are never counted, never the list's preview, never given receipts), 4 undecryptable (a placeholder for a queue row that could not be opened; the sender is the row's unverified claim), 5 a kind this build does not know (engine), 6 file. A `media` or `file` row keeps its caption in `body` and its list line in `card_title` ("2 Photos", the file's name), which search indexes |
| `message.state` | 0 queued, 1 sent, 2 failed, 3 received, 4 unsent |
| `attachment.kind` | 0 photo, 1 video, 2 card image, 3 avatar, 4 file. Engine migration `m9.media-send` adds `title` (a file's name), `thumb` (the ref's stand-in), `prepared` (0 while an outgoing photo or video is still as picked), `next_attempt_at` and `auto` (an incoming item that loads by itself: photos, and videos up to 25 MiB) |
| `attachment.kind` | 0 photo, 1 video, 2 card image, 3 avatar (a friend's profile photo: no `message_id`; the contact's `avatar_attachment_id` is the one shown, `photo_pending_id` the one on its way; engine migration `m8.profile-photos`, docs/decisions.md "Messages: profile photos") |
| `attachment.later` | 1: an incoming photo whose message came before its object (S12.8). `object_n` is the `n` of the last edit that named it, `asked_at` and `asks` its questions |
| `attachment.direction` | 0 incoming, 1 outgoing |
| `attachment.state` | incoming: 0 remote, 1 downloading, 2 stored, 3 failed, 4 expired, 5 deleted; outgoing until accepted: 10 local, 11 uploading, 12 finalized, 14 cancelled; once accepted an outgoing row uses 0 to 5 like an incoming one (S12.4) |
| `outbox.kind` | 0 message, 1 edit, 2 unsend, 3 reaction, 4 receipt, 5 control (membership), 6 repair (a resend request or its answer) |
| `outbox.state` | 0 waiting (attachments not finalized), 1 ready, 2 sealed, 3 failed, 4 expired, 5 accepted (an edit or reaction the server took; kept only as the pending drawing until its own envelope is ingested) |
| `outbox.source` | 0 app, 1 Share extension handoff |

### Column notes

- Group photos (engine migration `m13.group-photo`, protocol §9 `group_meta`):
  `conversation.avatar_attachment_id` is the group's photo as shown (an attachment row of kind 3,
  as a friend's photo; the file is `avatar-<SHA-256 hex>.jpg`), `photo_pending_id` the one on its
  way, `photo_seq` the order of the newest word about the photo (a change's `seq`, a repeat's
  `min(of, seq)`; a word below it changes nothing, and one at it only brings a ref; 0: no word,
  and after the chat was deleted), `photo_fresh_until` until when the server
  holds a copy as far as this device heard, `photo_hash` the picture that word named (NULL:
  none), `photo_by` the contact who changed it (NULL when only a repeat said so), and
  `photo_repeat` 1 while this device owes the group the photo again and could not send it. A
  photo line's and a name line's row names the device that sent it (`author_device`), so the
  history log's record of it is forgotten with the chat. The shown row keeps the ref this device fetched or uploaded itself (id, key, hash, size,
  expiry), for sending the photo again. A `system` message row for a photo holds `{"photo": "<hash hex>"}`
  (empty: removed) in `card_data`, with `"repeated": true` when it is the photo of the photo line
  before it.

- Profile photos (engine migration `m8.profile-photos`): `conversation.profile_sent` is 0 owed,
  1 sent, 2 the name went and the photo is still owed (a request refused the upload);
  `conversation.profile_photo_ref`, `profile_photo_hash`, `profile_photo_expires` are the ref this
  device last sent there, the SHA-256 of the photo it carries and the server's deletion time;
  `contact.photo_at` is the server time of the newest profile that spoke about the friend's photo.

- `message.sort_key`: the conversation `seq` once known; while unknown, `2^62 + message.id`, so a
  pending message sorts after every ordered one. When the `seq` arrives, both columns change in
  one statement. Bubbles are drawn in `sort_key` order only.
- `message.counted`: 1 when the message counts toward the badge under the notifications rules at
  arrival (D10). `conversation.unread_count` counts unread messages from others (bold row, own
  count); `unread_badge` counts those with `counted = 1`; `unread_pings` those that mention or reply to
  you (`notify` is a ping).
- `message.last_effect_seq`: the `seq` of the last `text` edit applied; a `text` edit with a
  lower or equal `seq` changes no text (S6.6). A `card_data` edit neither reads nor sets it (its
  own guard is once per message, D2).
- `message.reply_to_*`: the target's author and client id are always kept; `reply_to_id` is set
  when the target is present locally ("Original message not available" otherwise).
- `message_evidence`: one row for each received message and one for each edit (`text` or `card_data`) applied to
  it, while it may be reported (D6), deleted at `keep_until` (30 days). A report of an edited
  message sends them all, so the text on screen is proven (protocol §12).
- `conversation.preview_message_id`: the list row's preview. Not a foreign key; it is recomputed in
  the same transaction as any change to the newest messages.
- `conversation.summary_unread`, `summary_last_seq`: this conversation's `unread` and `last_seq`
  in the last `GET /unread` (D10), `summary_unread` lowered by local reads until the next summary
  (S6.11).
- Own edits and reactions wait in `outbox.content` until their own envelope is ingested; the UI
  draws them from there (S6.13, S6.18). No table holds an optimistic copy.
- `replay`: the one idempotency key (R1). `sent_at` is the envelope's `sender_ts`, or the
  client id's time for a key written by a deletion (R4).
- `conversation.read_seq`: the account's read position (max of local reads, summaries and pushes);
  `read_seq_sent`: what this device last told the server.
- `account.device_key_hash`: SHA-256 of this device's Ed25519 public key. It binds the file to
  the device keys in the Keychain (section 11).
- `account.queue_committed`: the highest queue number whose effect is committed.
  `queue_acked`: the last acknowledgement the server confirmed.
- `queue_hold`: unused (S6.4): no attachment holds the acknowledgement. The table stays
  in the schema so no migration is needed; nothing reads or writes it.
- `reaction.emoji` NULL: the reactor removed the reaction; the row keeps its `seq` (S6.6).
- `message_edit`: the content before each user edit (text and card), for "history on tap". Card
  edits (D2) write no row.
- `trust_state`: a generation that triggers bump whenever trust data changes (S6.19).
- **Protocol state.** These hold what the protocol spec tells a device to remember; their rules are
  the protocol's, not this spec's.
  - `contact.key_state`, `candidate_list` (the candidate `DL` and `sig` while `changed`) with
    `candidate_q` (the queue number of the row that carried it; NULL when it came out of band),
    `device_list` (the accepted `DL` and `sig`); `contact_list`: every list of the contact's
    chain, and of chains it left (`current_chain` 0), for checking old commits (protocol §5, §10).
    The account's own lists are the rows of its own contact (`account.self_contact_id`).
  - `contact_device`: every device ever listed. `removed` 0 listed, 1 removal pending (learned
    out of band at `removal_learned_at`), 2 removed at queue number `removed_at_q` or for good
    (protocol §5 "Verification over time").
  - `peer_prekey`: the signed prekeys last fetched, the current and the next window.
    `own_prekey`: this device's windows; `watermark` and `retired_at` from the queue page;
    `delete_by` = `not_after` + 30 days + 1 hour, or 182 days with long keeping, as known when the
    key was made; what the server has promised since decides when a key goes (S13.8).
    `engine_value` "prekeys.long" holds what the server said of long keeping and to which device;
    "queue.read-to-end" when the queue was last read to its end.
  - `membership_change`: the receive chain and, with `received` 0, commits validated ahead of
    their queue row (the send state, `conversation.send_version`). `change` is the commit `C` and
    its `sig`; `seq` is the commit's. A DM may hold several create commits (protocol §10 rule 9),
    hence `seq` in the key.
  - `held_envelope`: decrypted envelopes that wait for a device list (`unverified`), for the
    user's Accept (`held`), behind a commit that waits, or for their conversation to begin, with
    their queue number and `seq` for the re-check. The re-check runs at that place: the queue
    number for the sender's device, the `seq` for the membership version. What may wait is limited
    (`FixedChoices`), each limit with a room for friends and one for everyone else: friends are the
    accounts in `friend` or with `contact.state` 1, without the blocked ones, and the own account,
    judged when a row is counted. Nothing that waits goes for something newer.

    | Waits for | Limit | Past it |
    |---|---|---|
    | a commit of a conversation that is here (one room for all) | 64 commits and 1,000 envelopes a conversation; 400 and 6,000 with long keeping, whose queue may bring six months of a group at once | commits: "Can't verify this group."; envelopes: `undecryptable` |
    | its sender's list or an Accept, in a conversation that is here | 1,000 envelopes an account and 5,000 in all; 6,000 and 12,000 with long keeping | header alone, 1,000 messages, then a failure record |
    | a conversation that is not here | 1,000 envelopes a conversation, 1,000 an account, 5,000 in all | a friend's message: header alone, 1,000; else `not_member` |
    | the same, `commit` rows (`held_commit`) | 400 an account, 1,000 in all, and the limit of one conversation | the row is passed over |

    A header alone keeps its signature (`reason` 4); a reaction has none to keep. Once its sender is
    known and its conversation here, it is checked as its envelope would be, but for the body: a
    member's ends as `undecryptable`, with its placeholder (protocol §11), any other as what the
    check says. The placeholder becomes the message if the same envelope comes again, from the queue or the history
    log. What waits for a conversation that is not here waits 30 days, then it is a `not_member`
    failure. Those days do not end while a commit of it waits or any contact that is not deleted is
    `changed`, whose Accept may begin it, and they start again at an Accept. In a conversation that can't be verified
    nothing new waits but the account's own delete; what came before the commit that closed it, or
    before the first that waited, is judged by its last good members, which the closing write
    stores. Where a commit before that one is not to be had, those members say nothing of a later
    row: what has a `seq` after the last commit that verified goes with the conversation, but for
    the account's own delete. An envelope from a device that was
    removed before its place can never open: it goes at the age of step 7.
    A row whose wait changes (its commit came, its sender waits for an Accept) stays and counts in
    the other room, also where that is full; no account counts for more than its share of it. One
    that waited behind a commit and whose sender's device is unknown has that sender's list asked
    for, once a pass.
    At start and at each connect the queue is read first, and what waits is gone through behind
    that, a conversation at a time; connects during that pass are served by one more. Before a row
    is refused or cut to its header for want of room, what fills the room is gone through, once for
    each read of the queue: the conversation's, or all of it for the rooms by account. Where that
    got no answer and the room is still full, the batch ends as with a lost connection and the row
    stays in the queue; after 10 such tries in a row the row is refused, and so are later ones until
    a try gets its answer or has room, so the queue goes on.
    Nothing is given up for its age where the server or the store gave no answer.
  - `receive_failure`: protocol §11's failure records, and the resend-request counters for
    `undecryptable`.
  - `sent_record`, `sent_audience`: for 7 days, what each sent bundle of class `message` was sealed
    from (membership version and hash, reply, body bytes) and the other accounts' devices it was
    sealed to, each with its `notify` and the count of resends answered (protocol §11). Written in
    the transaction that stores the sealed bundle, so before its first POST; sealed again, the
    record is the new bundle's. Control bundles are not kept: one that does not open leaves no
    placeholder. `target_client_id` is the message a reaction is on, or the one a copy for someone
    left out was made of (NULL for a message).
    Triggers on `message` delete the records of a message, of its reactions and of its copies when
    the message is deleted, unsent or goes under a new client id (S6.6, S6.6a), so no write that
    ends a message can leave them behind. A rebind deletes them all: only the device that sealed a
    message answers for it.
  - `conversation.request_generation`: the DM request generation from `conversation_state` rows
    (wire §8).
  - `conversation.ingest_seq`: the highest `seq` of any `envelope` or `commit` row processed for
    the conversation, whatever its outcome, set in the row's batch. A row whose `seq` is not above
    it is refused (protocol §10 rule 3). A `commit` row equal to a commit already held is
    skipped before this check when it is already in the receive chain (`received` 1; a returning
    device gets its head commits again); one held with `received` 0 is applied and becomes 1. It is not
    `last_seq`, which follows stored messages and the outbox's answers. A rebind keeps it: `seq` belongs to the conversation, not the device.
- `report_outbox`: a report the user confirmed, as the exact request bytes (manifest, items and
  signature, wire §12), written in one transaction when they tap Send. Because it holds the
  evidence itself, the 30-day evidence expiry cannot empty it. It is sent with backoff as S6.15's
  last row, and deleted on `202`, on `409 report_conflict` and on any 400 or 413 (a bug: logged);
  on `429` it waits `retry_after_s` (moderation 12).
- `pending_rebind`: S11.1's journal.
- No CHECK constraints on product limits (body length, edit count, pins): limits live in
  `FixedChoices` (`MessagesRules`) and may change; SQLite cannot alter a CHECK without rebuilding
  the table. The engine enforces them before writing. The only CHECK is the single `account` row.

### Search index

`message_search` is an external-content FTS5 table over `message` (section 10). Its three
triggers keep it in step with the four text columns only, so `seq`, `state` and counter updates
never touch the index. The `trust_*` triggers bump `trust_state` (S6.19).

## 6. Writes

Data writes go through `writer.write` (one `BEGIN IMMEDIATE` transaction each) in unstructured,
uncancelled engine tasks. `VACUUM`, `checkpoint` and `PRAGMA optimize` go through
`writeWithoutTransaction`, which the same serial writer runs. A user action waits at most one
batch.

### Own actions, self copies and deletion: what must hold

Sections S6.5, S6.6, S6.6a, S6.13 to S6.18 and S6.21 follow from five invariants and four rules.
A change to any of them is checked against this list first.

Invariants:

- **I1 One order.** What a conversation stores (its messages, their text, edit history and
  count, reactions, unsent state) changes only when ingest commits a queue row (S6.1 to S6.6), in
  queue order, which for one conversation is `seq` order (protocol §10 rule 3). The author
  does not matter: this device's own edit is applied where everyone's is. Three local writes
  exist beside ingest, and none adds content an envelope would not: a send or handoff import
  inserts the own message as queued; a POST answer fills that message's delivery fields; an
  unsend or a deletion erases. So two devices of one account that committed the same rows store
  the same content (a row one of them held is limit L5).
- **I2 At most once.** An envelope has an effect on a device at most once, however often and in
  whatever order, with whatever `seq` or queue number, the server delivers it.
- **I3 Deleted stays deleted.** No message row holds a `seq` at or below its conversation's
  `cleared_seq`, and a message this device deleted never returns: not by an envelope, an answer,
  a resend or a handoff import.
- **I4 Unsent stays unsent.** A message in state 4 never gets content again, and never leaves
  state 4: no answer, refusal, expiry, Retry or rebind changes its state.
- **I5 The outbox is not state.** An outbox row sends and draws what is pending. Deleting every
  outbox row would change no stored content. No rule reads an outbox row to decide whether an
  envelope applies.

Rules:

- **R1 One key.** A `replay` row `(sender account, sender device, client id)` means: this
  envelope is consumed on this device. It is **checked** in four places only: opening step 8
  (protocol §8), where a hit is `duplicate` and changes nothing, with no exception; before a
  placeholder is stored for a row that does not open (S6.5); for the original client id of a
  `resend`, before it fills a placeholder (S6.5); and handoff import step 1 (S6.21). It is **written** in two places only: by ingest, in the transaction that
  commits the envelope's outcome (applied, parked, or discarded by R4), and by R4. A send writes
  none.
- **R2 One apply path.** A device's own `self` copy is an ordinary envelope. It passes every
  opening step, it is new the first time (R1), and it is applied by S6.5 and S6.6 like an
  envelope from anyone (S6.18).
- **R3 The outbox follows.** An outbox row ends by its answer (S6.15), by ingest of the envelope
  with its client id (S6.18), or by a deletion. An answer acts only through its outbox row: when
  the row is gone, the answer changes nothing.
- **R4 Two deletion marks, one gate.** A deletion leaves `cleared_seq` (S6.6a) and replay keys.
  **The key:** when a client id of this account stops naming a message row on this device (the
  row is deleted, or Retry gives the message a new client id), the same transaction writes the
  key (this account, this device, that client id), `sent_at` the id's own time. A placeholder
  (kind 4) is not a message: it was never authenticated, so its deletion writes no key, and
  its failure row stays to stop a second placeholder (S6.5, S6.6a). **The gate:** a
  message row is inserted, and a `seq` is set on one, only above `cleared_seq`. An envelope of a
  message kind at or below it writes its replay key and nothing else; an answer at or below it
  deletes the message (which writes its key).

Why they hold:

- I2: an envelope's effect and its key commit together (R1), and step 8 refuses a key that
  exists. Keys live 213 days, and an envelope older than that is `stale` on every device (protocol §11).
- I3: a deleted message was stored by ingest (its key exists), or was this account's own (R4
  writes its key), so its envelope is `duplicate` and its handoff record is discarded. An
  envelope this device never stored arrives at or below `cleared_seq` and stops at the gate, or
  above it, and then it is not something this device deleted (limit L2).
- I4: every writer of content checks state 4 (S6.6); the self copy of an unsent message fills
  delivery fields only (S6.18); every rule that sets a message's state says "unless 4" (S6.15,
  S6.18, S11.1), and an unsent message has no Retry.
- I1, I5: an own edit or reaction writes nothing but its outbox row (S6.13); the stored rows
  change in S6.6 when its envelope is ingested, whether the outbox row still exists or not.

Accepted limits:

- **L1 The server orders.** `seq` and queue numbers are the server's and are not signed. A server
  that gives two devices different orders can make their stored content differ. It cannot make a
  device apply anything twice, bring back anything deleted or unsent, or store content its author
  did not sign.
- **L2 The server can delay.** An authentic envelope this device never committed can be delivered
  late, up to 61 days (213 with long keeping), and is then new. It is shown with its sender's time. This includes a
  message that was only ever a placeholder here ("Waiting for this message.") deleted with its
  conversation: the device never held its content, so if it opens later, above `cleared_seq`,
  it is new. The placeholder itself and a `resend` for it do not return (S6.5).
- **L3 A send in flight when its conversation is deleted here** is gone on this device (R4), but
  if the server took it, the others got it and the account's other devices show it. A pending
  unsend, edit or reaction deleted with the conversation is never sent: unsend is best effort, and what must be gone for everyone is unsent before the conversation is deleted.
- **L4 No self copy, no own edit.** If a device's own copy of its edit or reaction never arrives
  (its queue row expired, a restore, a rebind), that effect is missing on this device only; the
  pending drawing ends when the item expires (S13.6, S11.1).

- **L5 A held envelope is applied late.** An `unverified` or `held` envelope is applied when
  it is released, after rows that followed it. While the author stays within 5 edits, the text
  and the count end the same everywhere (the text edit with the highest `seq` wins, and a late
  one still counts, S6.6), but the history differs on the device that held an edit: that
  edit's row is missing, and the next row holds the content from before it. If the author's devices together sent more than 5 edits (each device enforces 5 on what
  it has stored, so only a race between them can), the device that held one may keep a
  different one of them as the text. Recomputing the first 5 by `seq` would need every edit
  kept; a hold is rare (a new device whose list could not be fetched, a changed key awaiting
  Accept), so this is accepted.

### Receiving (the queue)

- **S6.1 One owner, in order.** One ingest actor owns the queue: it alone fetches, writes
  batches and acknowledges, so two batches never overlap. Entries are processed in queue-number
  order. A batch is a **prefix** of the fetched page: if an entry needs the network before it can
  be decided (an unknown device list, a commit gap), the batch ends before it, commits, and
  processing resumes from that entry after one fetch. An **envelope** the fetch does not settle,
  or whose fetch fails, is stored `unverified` (S6.5) and the queue moves on. A **`commit` row**
  waits for its fetch with the backoff of S6.15: the chain cannot skip it, and the fetch needs only
  the network the queue itself needs. Once the fetch answers, the row is applied or, if the chain
  does not validate, the conversation becomes unverifiable (state 4) and the queue moves on.
- **S6.2 Batch size.** At most 100 entries or 4 MB of decrypted content per write transaction,
  whichever comes first. Target: under 50 ms of writer time for 100 text messages on the Duo,
  `fsync` included (section 9).
- **S6.3 What runs where.** Outside the transaction: HPKE decryption (it needs only this device's
  prekeys) and card parsing. Attachment bytes are fetched after the commit (S6.4). Inside the transaction, entry by
  entry and in order, protocol §8 "Opening" steps 4 to 11: bindings, the sender's signature
  against the pinned device list at the entry's queue number, timestamp skew, the replay check,
  the body, membership at the chain version that covers the entry's `seq`, then the writes. Authorization
  therefore always sees the state left by the entries before it in the same batch, and any user
  action committed before the batch. Verifying inside costs about 0.1 ms an entry (Ed25519),
  inside the S6.2 budget.
- **S6.4 Attachments and the acknowledgement.** No
  attachment holds the queue. The transaction that stores a message also writes one `attachment`
  row per photo, video, file and card picture, state `remote` (0), carrying the ref's server id,
  key, SHA-256, size and `expires_at`: that row is the pending download, and it is durable before
  the acknowledgement. The bytes are fetched after the commit (S12.3; card pictures at once, then
  once per run while their row waits). Why the acknowledgement need not wait: it deletes only the
  queue row, which the commit already made redundant; the sealed object stays on the server until
  its own `expires_at` (30 days, api §9) whatever the acknowledgement, and the row names it. A kill
  at any point is safe: before `COMMIT` the batch is redelivered; after it the row is there, and
  the next run's transfer loop fetches what is still `remote` (`AckDurabilityTests`). Outcomes of a
  fetch: installed commits `stored`; gone (410) commits `expired`; a bad object or hash commits
  `failed`; a network failure leaves the row `remote` for a later try. The earlier design (hold
  the acknowledgement at the lowest unfetched photo up to 2 MB or card picture, `queue_hold`) is
  dropped: it bought no durability the row does not already give, and it held every later
  message's acknowledgement behind one slow picture.
- **S6.5 One outcome per entry.** The results are protocol §8's and §11's (D17). Each envelope
  entry ends as exactly one of:
  - **`undecryptable`** (no private prekey, or HPKE fails; for example the prekey is gone after
    a restore): nothing is authenticated, because the signature is inside the sealed bytes. A
    `receive_failure` row keyed by the queue row's cleartext conversation, sender and client
    id (per conversation, so a forged row in one conversation cannot stop a placeholder or a
    resend in another), and a
    placeholder `message` row of kind 4 ("Waiting for this message."). No replay record, so a
    forged row cannot block the real message. **No placeholder is stored**, only the failure
    row, in five cases, and no `resend_request` is sent for a failure row without a
    placeholder: (e) the row's `seq` is at or below `cleared_seq` (R4's gate); (d) a failure row for the row's conversation, claimed sender device and client id already
    exists
    (the row has its placeholder, was refused one, or the user deleted it with its
    conversation: it is not made twice); (a) the row's claimed
    sender account and client id already have a message row, or a replay key under any sender
    device (a consumed or deleted message redelivered after its prekey went must not return,
    R4; any device, because a rebind changes this device's id and R4's keys carry the id of
    the time; the check reads keys and writes none); (b) the client id's own time (UUIDv7) is
    more than 213 days behind or 10 minutes ahead of now (opened, it would be `stale`, and its
    replay key may be gone, S13.2); (c) the claimed sender device is this device (it holds the
    content itself, in its outbox or a handoff record). The engine sends `resend_request`s by the
    counters in the failure row (protocol §11). A message, its history record or a `resend` that later opens for the
    same conversation, sender and client id fills the placeholder row in place and deletes the
    failure row: its place, `counted` and the unread count stay, nothing alerts, and no evidence
    for a report is kept. A `resend` is applied only when its original's failure row in the resend's own
    conversation still has its placeholder, not unsent, and the original has no replay key; otherwise only its own
    replay key is written. It and its original are one transaction. When the recovered body is not a
    message (a reaction, `met`), the placeholder is deleted, the unread count (S6.12) is made again and the
    body is applied as its S6.6 effect at the
    placeholder's `seq` (the original row's, not the resend's), checked like any effect
    released late (L5). An edit of a placeholder is parked (S6.6) until the placeholder is filled,
    and goes when it is unsent; an edit whose words the message has already marks it edited and
    keeps no earlier version. Of several edits, the ones before the last stand in the list of earlier
    versions after the newest words: the first words are not known here (a placeholder deleted with its conversation keeps its failure row without a
    message, S6.6a). After 7 days the placeholder reads "This message couldn't be opened.";
  - **`malformed`, `forged`, `stale`, `not_member`, `membership_fork`**: a `receive_failure` row
    only, no content and no replay record (a redelivery fails the same way). An envelope that
    fails, whatever the result, fails alone: one member must not be able to stop a group with a
    crafted envelope. Only a `commit` row that forks the chain sets the conversation's state 4;
  - **`duplicate`**: every check before the replay check passed, and `INSERT INTO replay (...)
    VALUES (...) ON CONFLICT DO NOTHING` changed no row (`changesCount == 0`): no other effect,
    whoever sent it (R1);
  - **`unverified` or `held`**: a `held_envelope` row with the decrypted bytes, its queue number
    and `seq`, within its room (S6.1); no replay record yet. One too old for step 7 is `stale` now,
    and its age is not checked again. A row without `membership_version` was stored unjudged: its
    re-check judges it by the time it came; where its conversation began later, an Accept may have
    moved that, so the server's time counts if it is the earlier one, and without one its age is not judged. It is re-checked from step 5, at its own queue number and
    `seq`, when the list arrives, the user accepts or its conversation begins, and then ends as
    one of the other outcomes, with the same failure row. A re-check that failed only for the moment
    (no network, a full disk) leaves it waiting; one whose values the store refuses for good ends as
    `undecryptable`, and goes even when that failure row is refused too. A row at or below the
    conversation's deletion (S6.6a) is not stored;
  - **applied**: the replay record, then the message, edit, reaction, unsend, receipt, `sync` or
    other effect (S6.6). A message kind whose `seq` is at or below `cleared_seq` writes the
    replay record only (R4's gate);
  - **parked**: the replay record, then an edit, reaction or unsend whose target is not stored yet,
    or is stored only as a placeholder (kind 4: a placeholder is never an effect's target),
    goes to `pending_effect`, and is applied in the transaction that inserts the target.

  A `commit`, `device_list`, `account_deleted`, `conversation_state`, `request_accepted`, `block`
  or `void` row is applied to its tables (or skipped, for `void` and unknown kinds) in the same
  ordered batch. `account_deleted` sets the contact's state 3 and deletes nothing.
- **S6.6 Effects.** Applied in the batch's order, each checked against the stored target:
  - an edit or unsend is applied only when its author is the target's author. A `text` edit:
    only within the edit window and count (`MessagesRules`: 15 minutes, 5 edits) and only when
    its `seq` is above `last_effect_seq`; an edit that fails only that last check (a held edit
    released late, L5) changes no text and writes no history, but adds 1 to `edit_count`. Only
    `text` edits read or set `last_effect_seq`. A `card_data` edit: only once per message, within 24
    hours, for a card that has only its address; it does not count toward the 5 (protocol §9); an unsend only when its `sent_at` is at most 24 hours after
    the target's `sent_at` (D13). The same checks run when a parked effect is applied; one that
    fails is dropped. A user edit first copies the current content into `message_edit`; a card
    edit (D2) replaces the card columns only and writes no history;
  - unsend is terminal: once a message is unsent, later edits and reactions to it are dropped;
  - a reaction replaces the reactor's row only when its `seq` is higher; removing a reaction keeps
    the row with `emoji` NULL and its `seq`, so an older reaction arriving late cannot return;
  - **unsend erases, in one transaction:** `body` and every `card_*` column set to NULL (the FTS
    trigger removes the words), state 4; `edit_count` and `last_effect_seq` 0 and `edited_at`
    NULL (so an unsent row is the same on every device, whatever was applied before); its `message_edit`, `reaction`, `message_evidence` and
    `pending_effect` rows deleted, and every `held_envelope` row of the conversation whose
    body names it as target (decrypted text must not outlive the unsend; no key is written
    for it, it was never authenticated); its attachments set `deleted` with `key` NULL, keeping
    `file_name` until the file is gone (S12.5); other outbox items that target it and are not yet `sealed` deleted, and `sealed` ones keep only their sealed bundle (`content` emptied); nothing, not a late edit copy (S6.18) and not a handoff import (S6.21), writes content into a message in state 4 (I4); its `sent_record`
    and `sent_audience` rows deleted (they hold the body and attachment keys), and those of
    every edit or reaction that targeted it (`target_client_id`); drafts
    replying to it lose the reply. Replies that quote it show "Original message not available".
    An own message unsent before it was ever POSTed (outbox `waiting` or `ready`) is cancelled:
    its outbox row is deleted and nothing is sent. Once `sealed`, the send may already be on the
    server, so it is kept until answered, and the unsend is queued after it (S6.16 keeps the
    order); the local erasure happens at once either way. A message with an earlier try that had no
    answer is settled by the server's answer or by its own copy, whatever its state (S6.15).
- **S6.6a Deleting a conversation** is one transaction with a cutoff `c`.
  - **The user's own action:** `c = max(last_seq, ingest_seq)`, everything this device has
    processed. Every message row of the conversation goes, those without a `seq` too, with every
    outbox item, held envelope and parked effect of the conversation and its draft. The state
    becomes 3 (a tombstone). Then a `sync` item (`delete_conversation`, `through_seq` = `c`) is
    queued for the account's other devices.
  - **A `sync` from another device:** `c` = its `through_seq`. Message rows with `seq` ≤ `c`
    go, with the held envelopes and parked effects of the conversation whose `seq` ≤ `c`.
    Messages with a higher `seq` or none, their outbox items, and the draft stay. The state
    becomes 3 only if no message remains. A received `sync` never queues one. It counts whatever
    this device knows of the conversation's members.
  - **A conversation that is not here:** the deletion, from a `sync` or the account's record, is
    noted by the conversation's server id (`chat_delete`), and the envelopes that wait for it with
    `seq` ≤ `c` go. A group begins with `cleared_seq` at the highest place noted. One whose commit
    that added this account is at or below it begins in state 3, as does a readmission at or below
    `cleared_seq`; a later one makes the group active or a request, and a deletion that arrives
    after it leaves the group in the list.
  - **An id that comes below `cleared_seq`** in a conversation that is not in state 3 is noted with
    `through` = `-1`: not applied yet, no cutoff (messages-account-data.md, "A new delete at the
    same point"). State 3 raises it to `cleared_seq`.

  In both: `cleared_seq = max(cleared_seq, c)`. Deleting a message row deletes its evidence,
  edit history, reactions, attachment rows (files: S13.1; the FTS triggers remove the words),
  the outbox items that target it (not an unsend when another device made the delete: it loses
  only its message row and still reaches the others), and its `sent_record` and audience with those of the
  effects that targeted it (`target_client_id`); and it writes the key of
  every deleted row this account authored (R4). A deleted placeholder (kind 4) writes no key (it
  was never authenticated, and a key from a forged row could block a real message elsewhere);
  its `receive_failure` row stays, without a message, so the same ciphertext makes no second
  placeholder and a `resend` for it is dropped (S6.5; L2 for the message itself). S10.4's checkpoint follows. Nothing of it can be resent afterwards
  (protocol §11 rule 2). A message stored later, above `cleared_seq`, makes the conversation
  active again, or left when this account is out of the group by then. Commits that wait
  (`held_commit`) stay: the group is made of them. Nothing at or below `cleared_seq` goes to the
  history log.
- **S6.7 Cursor.** The same transaction sets `account.queue_committed = max(queue_committed,
  last queue number of the batch)`; within one queue it never decreases. Invariant: every queue number at or below
  `queue_committed` is complete (its attachments as durable `remote` rows, S6.4). A crash before `COMMIT` loses the
  batch and nothing was acknowledged.
  The queue can begin again at 1: the server is behind this phone (a restore), or the phone signs in
  again and keeps its store. One transaction then sets both numbers to 0, and in it the trigger
  `queue_begins` raises the queue's count (`engine_value` `queue.count`, from 1) and clears the
  prekeys' `watermark`s, which the server names again. A place that outlives its queue is kept with that count: a removal and the rows
  of a waiting change in `trust_record` (`n` beside `q`), `held_envelope.queue_count` and
  `held_commit.queue_count`. Places compare by the count, then the number; one stored before there
  were counts has 0. A row taken now is later than every stored place. The columns, which
  triggers fill, are `m29.queue-count`.
- **S6.8 Acknowledgement after commit.** After `COMMIT` returns, the ingest actor acknowledges up
  to `queue_committed` (no attachment holds it, S6.4), and only when that is above `queue_acked`. It never acknowledges above `queue_committed`. On the
  server's answer it stores `queue_acked = max(queue_acked, floor)` in its next write. A crash
  between commit and acknowledgement makes the server redeliver; S6.5 turns every redelivered
  entry into a replay. The batch is shown before that: once the batch is stored, its receipts and
  read state too (in a write of their own) and late mention cards are taken back, the lists and the
  open chat are published, and only then it asks for its acknowledgement and read position. A
  stalled or failed request changes nothing shown. The next batch waits for neither: they go beside
  the line of batches (`tellServer`) in rounds, one at a time. A round acknowledges the highest
  committed place, then sends the read positions due. Batches that end meanwhile share the next
  round. The order holds in a round, not for a batch: a round may name a place whose batch is still
  being published, and may carry the read position of a batch that the next round acknowledges. A
  drain in the background says it is done only once the rounds have ended, also when it found
  nothing new; an acknowledgement still owed then is tried once. A batch's rows, their acknowledgement and its answer belong to the
  same queue position: the transaction that stores a row checks it, and a queue that begins again
  cancels an acknowledgement on its way, whose answer is then not recorded.
- **S6.9 Counters in the same transaction.** Inserting, unsending or deleting a message and
  moving `read_seq` update `conversation.last_seq`, `unread_count`, `unread_badge`,
  `unread_pings`, `last_activity_at` and `preview_message_id` in the same transaction. Invariants,
  checked after every scenario step, with `U` = `message` rows of the conversation where
  `author_id` is not this account's contact, `state` is not 4, `kind` is not 3, and `seq >
  max(read_seq, cleared_seq)`:
  - `unread_count = COUNT(U)`; `unread_badge = COUNT(U WHERE counted = 1)`;
    `unread_pings = COUNT(U WHERE notify = <ping>)`;
  - `last_seq = MAX(seq)` over the conversation's messages, or its previous value when none;
  - `last_activity_at` = the list's time (`MessagesEngine.listTime`): the later of
    the `server_at` of the message with the highest `sort_key` below 2^62 that is not kind 3, and
    the newest `sent_at` of the user's own messages not yet ordered (`sort_key` from 2^62);
    `created_at` when it has no message (none yet, or its only one deleted for me or taken back).
    Never the time this phone wrote the row (a deletion reads it again, `relist`): migration
    `m15.list-time` dated every row by its messages once, and `m25.empty-chat-list-time` again
    for the chats m15's rule left at a gone message's time;
  - `preview_message_id` = the `id` of the message with the highest `sort_key` that is not kind 3,
    or NULL.
- **S6.10 Change events.** The engine knows what each write changed. It registers one
  `afterNextTransaction` callback per write that yields a `MessagesChange` (conversation ids;
  message ids inserted, updated, removed) to an `AsyncStream`. Events arrive in commit order, and
  only for committed transactions. The UI diffs from these events and reads through readers; it
  never polls.

### Unread state

- **S6.11** Two numbers, kept apart:
  - **Rows** (bold, and each row's own count) come from local messages: `unread_count`.
  - **The caption** shows the server's count (owner decision, notifications doc):
    `SUM(summary_unread)` over active conversations. A summary replaces `summary_unread` and
    `summary_last_seq` for every conversation it lists and sets `summary_unread` to 0 for active
    conversations it omits. Until the next summary, a local read that moves `read_seq` from `a` to
    `b` subtracts, in the same transaction, the number of local messages with `counted = 1`, not
    from this account, and `seq` in `(a, min(b, summary_last_seq)]` (never below 0). Only messages
    the summary counted are subtracted, and only those the user read.
- **S6.12** The app fetches a summary at idle after launch, on each foreground, after the server
  confirms a read position this device sent, when the stream says another device moved a read
  position (D10), and 2 s after the last ingest batch that inserted a counted message. The engine
  keeps an in-memory counter of committed local reads; each request notes it, and a response is
  discarded (and a new request made) when a local read committed after its request started, so an
  older summary never restores counts the user already read. `read_seq` only grows: a local
  read or a summary's `read_seq` sets `read_seq = max(read_seq, value)` and recounts in the same
  transaction.
  - **Built:** the summary is fetched on each stream connect (which
    includes each foreground), after the device resends read positions the server has not
    confirmed. Since positions only grow, no request counter is kept. Both the listed
    conversations' `read_seq` and the summary's `reads` (api §7) move `read_seq` up. The caption's
    `summary_unread` (S6.11) is not built: the list's own counts are shown (docs/decisions.md,
    "Messages delivery").

### Sending (the outbox)

- **S6.12a A background wake** (protocol §7 rule 1, `collectAway`) reads the queue with the same
  reader, from the stored place to the head: each page is stored, then acknowledged, then the next
  is asked for.
  - It asks for no more after `FixedChoices.messagesAwayCollect` from the wake's start, or when iOS
    cancels it, and then waits at most `messagesAwayCollectSettle` for a batch being stored. What is
    stored stays, and the next read goes on there. A batch iOS freezes or ends in the middle is
    committed whole or comes again.
  - With Plain in front when that time is over, only the wake ends. Its read goes on, since the one
    in front waits for its page, until Plain leaves the front again.
  - Nobody looks: `delivered` receipts go, `read` and read positions never. No stream, no typing, no
    sound. Notifications stay as they are, and the icon keeps the last push's badge until Plain
    connects.
  - Nothing else of a message is fetched or uploaded until Plain is opened: photos, files, card
    pictures and friends' faces keep their waiting rows, and this account's own photo or a group's
    that has to go up stays owed (`AccountSession.picturesWait`).
  - Messages waiting to go go too, and the history log gets what was stored.
  - Signed out, ended, banned, in a sign-out's quarantine, or before the phone's first unlock:
    nothing is asked for.
- **S6.12b Messages that are gone** (api §6 rule 3, protocol §5 "Returning"). `engine_value`
  `away.loss` is 1 (noted), then 2 (shown); reading the line deletes it.
  - Noted in the transaction that passes an expiry above `queue_committed`, or that binds a device
    again whose session the server ended. The second only when the queue was last read to its end
    (`engine_value` `away.contact`, written at most hourly) more than
    `FixedChoices.messagesLossAway` ago. Not at place 0 after the queue began again, and
    never for a new device.
  - At the connect after it, the device asks once who else is on the account. Another device that is
    neither dormant nor signed out covers the loss (its history log brings the messages): the note
    goes. Without an answer it stays for the next connect.
  - The app cannot know what the rows were: a reaction or a receipt that expired counts as a message.
- **S6.13 Send is one transaction.** A send inserts the `message` row (state queued) and its
  `outbox` row (state `waiting` until every attachment is `finalized`, else `ready`) together, plus
  outgoing attachment rows. An unsend of the user's erases the local rows at once, in the same
  transaction as its outbox item (S6.6). An **edit or reaction** of the user's writes only its
  outbox item: the message, its edit history, its edit count and the `reaction` row change only
  when the item's own envelope is ingested from the queue (S6.18), through S6.6 with the
  server's `seq`, exactly as an effect from anyone else and in the same order (I1). Until then
  the UI draws the pending edit or reaction over the stored state from the outbox item, and a
  refusal just removes it. No send writes a replay record (R1). The bubble is drawn from the
  in-memory value before the write returns (`sendMs` is optimistic); the write is not on the
  `sendMs` path. A Retry that gives a message a new client id (S6.15, S11.1) writes the old
  id's key in the same transaction (R4), so a late copy of the old send cannot add a second
  bubble.
- **S6.14 Seal, commit, then send.** Before the first POST, the engine seals the bundle and
  stores `bundle`, `bundle_hash` and `membership_version` with state `sealed`, in a transaction
  that commits before the request starts. Every retry sends those exact bytes, so the server's
  same-hash rule returns the first answer. The bundle is resealed only after a refusal
  that records nothing (D7); then `bundle` is cleared and the row returns to `ready`.
  `membership_version` stays: a row without it was never sealed.
  **A fresh client id.** The server takes a client id of at most 30 days, and `sender_ts` is its
  time (protocol §8). A `ready` message of a chat of two whose id is older than
  `messagesRenewIDAfter` gets a new one just before it is sealed, unless a try under the old one
  had no answer (`outbox.unanswered`, S6.15). One transaction moves everything that names it here:
  its `message` and `outbox` rows, its countdown, and the replies and reactions waiting behind it;
  a reaction gets a new id of its own, being as old. The old id's replay key is written (R4). Its
  edits become its words, and the queued ones go for the same reason. Nobody else ever saw the old
  id, so it stays one message everywhere. `sent_at` stays the time it was written on this phone; every other device shows the new id's time, when it
  went.
- **S6.15 Outcomes.** An answer acts only through its outbox row: it is looked up by client id
  inside the outcome's transaction, and when it is gone (its envelope was ingested first, or it
  was deleted) the answer changes nothing (R3). Only an outbox item of kind `message` ever sets
  a message's `seq`, `sort_key` or delivery state. An item whose `content` was emptied (its
  target was unsent while it was `sealed`, S6.6) cannot be resealed: on an answer that would
  reseal it or hold it, it is deleted, and so is its message row while that has no `seq` (nobody
  has it; its key stays, R4). The same holds for `rate_limited` and `clock_ahead`; after each of
  these a message that was not unsent is `ready` again without its bundle, so a later unsend finds one
  that never left. Each of these answers its own try (messages-api.md §5 looks for an earlier send
  first). No answer proves nothing: the same bytes go again, then the unsend. **An unsent message
  with an earlier try that had no answer** (its row was read as `sealed`, which an app that ended
  during the POST leaves too) is settled by the server's answer or by its own copy. The transaction
  that stores the refusal, or the one that clears the bundles of an earlier device id, adds a record
  to `engine_value` `outbox.unanswered` (`UnansweredSend`: client id, conversation, the device ids it
  was sent under, whether a countdown, whether unsent, when); an unsend made later marks it. The
  message's row goes as above. Its own copy, found by account and client id, queues the unsend with
  its `seq` and takes the record away in the copy's transaction (S6.18); an answer that comes after
  the copy queues no second one, and a history snapshot of it is not applied and leaves the log. A
  record not marked goes with the answer, the own copy or the message's row. At most
  `messagesUnansweredSends` are kept, the oldest not marked going first, each for 213 days as a
  replay key. A value that does not read, or holds an impossible time, is an empty list. Sign-out
  removes the records and the replay keys with the store; deleting the conversation here takes its
  records and leaves the keys (L3); a delete from another device leaves both, and the unsend goes. A
  photo or file held here for the accept (protocol §10A) with such a bundle keeps it meanwhile.
  A message in state 4 keeps it in every row
  below: where the table says failed or sent, an unsent message only loses its outbox row, and
  it has no Retry (I4). Every outcome below runs in one transaction.

  | Answer | Kind `message` | Kinds `edit`, `reaction`, `unsend`, `receipt`, `control` |
  |---|---|---|
  | accepted, with `seq` | `seq` and `sort_key` set when unset, `message.state` sent unless 4; outbox row deleted; outgoing attachments `sent` and installed (S12.4). When the answer's `seq` is at or below `cleared_seq`, the message goes instead (R4's gate) as the delete would have taken it, and the chat too when nothing past the delete is left; the unsend of one in state 4 is still queued | an edit or reaction is **not** applied by the answer: the answer only proves acceptance, and answers do not arrive in `seq` order. The outbox row becomes `accepted` (state 5) and stays, only as the pending drawing, until its own envelope is ingested from the queue (S6.18); other kinds: outbox row deleted |
  | `id_reused` (D7, D13) | as accepted, with the answer's `seq`: a bundle from this device with this id is committed. It cannot happen in an honest flow (protocol §14) and is logged | outbox row deleted |
  | stale membership, stale prekey, changed device list | back to `ready`, bundle cleared, resealed at once | same |
  | definitive refusal (blocked, not a member, too large) | outbox `failed`; message failed ("Not Delivered", Retry) | outbox row deleted. A refused edit or reaction changed nothing durable, so nothing is reverted; the pending drawing goes. An unsend stays erased on this device and the UI says it could not be unsent for everyone (string: D11) |
  | network error, timeout, 5xx | stays `sealed`; `next_attempt_at` by backoff 0.5, 1, 2, 5, 15, 30 s, then every 30 s; the UI shows "Sending". After 6 tries and 10 minutes it is `failed` ("Not Delivered", Retry) and keeps its bundle; each connect sends it again by itself within 24 h of the tap. A countdown answer never fails this way. After no answer at all (never after a 5xx) the wait is cut short once the server may be back, see below | same; a receipt is dropped after 6 tries and 10 minutes |

  **The server names a wait.** After a 5xx with `Retry-After`, to the bundle or to what sealing it
  asks for, nothing of the outbox goes before that time, in any chat (`engine_value`
  `outbox.server-wait`). A connect, Retry and a relaunch leave it, and the outbox goes on by itself
  up to 1 s later, at random. A 5xx is believed for at most 60 s (`messagesServerWaitLimit`): after a
  longer time named, one send asks again 60 to 70 s later, and the others go once it got through. The refused item also keeps its own backoff when that is longer, and
  never becomes `failed` by such an answer: a message held so for 10 minutes shows "Waiting to send"
  until the wait no longer holds it. A 429 holds only its own item. The acknowledgement keeps
  a wait of its own in the same way, after a 429 too (`queue.ack-wait`).

  **The server is back.** An answer after a try that got none, the stream's opening, Plain's return
  to the front and a network path that came back or changed bring the sends forward that wait only
  for want of an answer (`last_error` `no_network`). They go at a random moment within 1 s; one
  whose try was under way then, when that try ends without an answer. A wait the server asked for,
  a 5xx, a prekey wait, a send held for an accept and a countdown answer keep their own times. Each
  send is brought forward at most once in 30 s, and an answer counts only when nothing was answered
  during the last lost request, so small requests that get through never hurry a large one that does not.

- **S6.16 Order.** One outbox item per conversation is in flight at a time, oldest `id` first, so
  the server's `seq` order is the send order. One item is in flight at a time across all
  conversations; one that waits holds back only its own.
  **A message that waits for a friend** (protocol §7 rule 3) has `last_error` `prekey_wait` in a
  chat of two, state `ready`, or `uploading` for photos and files, which go up only when the
  message can go. The outbox passes it by, so no other chat waits for it; messages after it in its
  chat wait behind it, and a reaction, edit or unsend of another message goes past. It never
  becomes `failed` for waiting. Looks at the friend's devices let it go: one at a time, off the
  outbox's path, all friends waited for in one pass, on the ladder `messagesAwayLooks`
  (`attempts`, `next_attempt_at`). A connect, the chat opened, a new device list, an envelope from
  them and their devices read for another reason look sooner, at most once in
  `messagesAwayLookGap`. Nothing looks while Plain is in the background. Nobody blocked is looked
  for; an unblock looks again. Once one can take it, every waiting message of the chat begins its
  tries anew, and one whose uploaded objects end soon goes up again. It can be edited and unsent for
  as long as it waits; an edit becomes its words, with no edit sent. A deleted account ends the
  wait: "Not Delivered", and nothing of it is uploaded.
- **S6.16a Messages that did not open** are asked for from the device that sent them (protocol §11),
  a moment after the queue was read to its end at a connect, or after one failed while connected
  (`messagesAskAgainDelay`). One read finds them, by the index `receive_failure_to_ask`, which holds
  only failures with a placeholder: an account without one pays nothing more. The counter in the
  failure row and the request's outbox item are one transaction; a request goes for one chat and one
  device, 20 ids at most. Its item has the kind `repair`: taken only when nothing else is due and
  only with Plain in front, asked again before each POST whether it still holds, removed when it is
  refused or too old, never "Not Delivered". Under a new device id (S5.4) nobody would answer for
  what was sent to the old one: nothing of before is asked for.
  A request that comes in marks the `sent_audience` rows it may have (`asked_at`) and nothing else.
  Once the outbox has nothing due, the oldest mark becomes one `repair` item, `messagesAnswerGap`
  after the one before; taking the mark, the count (`answers`, `answered_at`) and the item are one
  transaction. The item names the kept send: its body is made when it is sealed, so an unsend or a
  delete before that leaves nothing to send. A send is kept when it is sealed, and a photo or file is
  sealed in once its object is whole, so an answer never names one on its way up. An answer that Plain's way to the background cut off
  keeps its sealed bytes and goes again, the same, with Plain in front.
- **S6.17 Receipts and read positions.** A queue batch makes one `receipt` item per sender and state
  (up to 100 messages each), and a group's `read` one for each new position. None replaces an older
  one: each names messages of its own. They are the exception to S6.16's order: they keep it among
  themselves and go after everything else that is due, since their place among messages means nothing
  to the reader; after
  `messagesSendsBeforeReceipt` other sends in a row one receipt goes first, so a long run never holds
  them back for good. The read position for the server (D9) is not in
  the outbox: `conversation.read_seq_sent` lags `read_seq`, and the engine sends while they
  differ.

- **S6.18 A device's own envelopes.** Every bundle carries a `self` envelope for each of the
  account's devices, the sending one too (protocol §8; an edit or reaction MUST, protocol §9).
  The sending device opens its own copy like any envelope (R2). It wrote no replay record when
  it sent, so the copy is new the first time and `duplicate` ever after (R1). Applying it, in
  the one ingest transaction:
  - **any kind:** the outbox row with that client id, if there is one, is deleted, whatever its
    state. The queue has the item, so nothing is left to send or to draw. The effect below does
    not depend on that row (I5);
  - **a message** with client id X is matched on `message_on_client` (conversation, this
    account's contact id, X); a placeholder (kind 4) is not a match here, S6.5 fills it. A row
    exists: the copy fills only delivery fields: `seq`,
    `sort_key` and `server_at` when unset, and state sent only when the state is queued or
    failed. It never changes content, so it cannot undo a later edit or bring back an unsent
    message (I4). Its outgoing attachments get S12.4. No row, but a record marked unsent (S6.15):
    its key is there, yet the copy is no `duplicate`; the unsend is queued, nothing is inserted, and
    the same copy again is one. No row: it is inserted as an own message,
    state sent (the Share extension sent it and the import has not run, or another device of the
    account sent it). Both pass R4's gate;
  - **an edit, reaction, unsend or receipt:** an effect under S6.6, with this account as author,
    checked and ordered like anyone's. An unsend finds its target already erased on the device
    that made it, and changes nothing.

  A copy from another device of the account is handled the same way; it has no outbox row here.
  Whichever arrives first, the POST answer or the copy: a copy that comes first deletes the
  outbox row, so the answer finds none (R3). An answer that comes first leaves a message's copy
  only `server_at` to fill; for an edit or reaction the answer applies nothing (S6.15), and the
  copy applies the effect and ends the pending drawing. There are never two rows for one client
  id: the unique index refuses it.

### Trust snapshot (extension input)

- **S6.19** The snapshot follows `trust_state.generation`, a one-row rowid table that triggers on
  `account`, `contact`, `contact_device`, `member` and the trust columns of `conversation` bump in
  the same transaction. The engine observes it with `observe(tracking: ["trust_state"],
  removeDuplicates: true)`. Why not observe those tables directly: `contact_device` and `member`
  are `WITHOUT ROWID`, and SQLite's update hook, on which the layer's observation rests, does not
  report `WITHOUT ROWID` tables. On each new generation the engine builds the snapshot bytes (D5)
  on a reader and publishes them as `trust.snapshot` by durable rename (S3.7), with the protection
  class set on the temporary file. The file is never written in
  place. Bursts coalesce. Its size is at most 1 MB (the Notification Service Extension's memory is
  small); past that, the oldest inactive conversations are left out, which the extension treats as
  unknown (fail closed).

### Handoff records (Share extension input)

- **S6.20 Writing (extension), signed in.** The extension reads the App Group's
  `Messages/session` file (S11.6). Signed in, a record is a directory `Handoff/<client id>/`
  holding:
  - `record.json`, written once: format version, session generation, client id, conversation
    server id, the content, and for each payload its file name, kind, type, byte size and
    dimensions; created time;
  - `lock`, an empty file. Every process holds an exclusive `flock` on it, taken without
    waiting, for every change inside the directory and for the whole of each send attempt
    (protocol §14). The kernel releases it when the holder dies or iOS ends a suspended holder;
  - the payload files (downscaled);
  - `bundle.bin`, optional: the sealed bundle, its hash, and for each payload the finalized
    attachment's server id, key, SHA-256 and `expires_at`. Today it is the bundle
    request's JSON, which carries its hash; no payloads.
  - `picture.jpg`, optional: a link card's picture (a card-sized JPEG), written with the record
    before its rename. `record.json` carries the card's words (`card`).
  - `picture-ref.json`, optional: the attachment ref of that picture as the extension uploaded
    it (id, key, SHA-256, sealed size, `expires_at`, width, height, thumb), durable before the
    `bundle.bin` whose card carries it. With `bundle.bin`, the import keeps the picture's file
    and its outgoing `attachment` row from this and uploads nothing; without this file the
    sealed card has no picture and the bubble shows none.
  - `sent.json`, optional, written after the server's answer: `{"seq", "accepted_at"}`. The
    import settles the outbox row with it in the same pass, so nothing is posted again.

  The directory is published by durable rename (S3.7) from `Handoff/.tmp-<uuid>/` with
  `record.json` and the payloads inside. If the extension can upload and seal, it publishes
  `bundle.bin` by durable rename **before** its first POST, and POSTs only those bytes. It holds
  the `lock` from the directory's creation until it exits.
- **S6.21 Import (app).** When signed in and the database is open, at launch and each foreground,
  the app imports each `Handoff/<client id>/` whose `lock` it can take (the extension is done with
  it, or dead) and whose generation is the current one (other generations are deleted unread). It
  holds the lock through these steps:
  1. **Consumed?** The record is consumed when a `message` of this account with that client id
     exists (a placeholder, kind 4, does not count: step 3 fills it in place, as S6.5 does), or the replay key (this account, this device, that client id) exists (R1: its copy
     was ingested, or its message was deleted, R4), or its client id is more than 213 days old
     (its key may be gone). A consumed record is never imported. If the message exists, is not
     unsent (state 4), and the record has `bundle.bin`, its `sent_record` and `sent_audience`
     rows are inserted if missing (the copy does not name the other recipient devices). Then
     skip to step 4.
  2. Copy the payload files to `Outgoing/<client id>-<n>` by durable rename (S3.7); a repeat after
     a crash finds them there.
  3. One transaction: run step 1's test again (a copy may have committed since). Consumed: do
     only what step 1 does. Otherwise insert the `message` (queued), one outgoing `attachment`
     row per payload, and the `outbox` row, `source` 1. With `bundle.bin`: the attachments
     `finalized` with its server ids, keys, hashes and `expires_at`, the outbox `sealed` with
     its exact bytes, and its `sent_record` and `sent_audience`. Without it: the attachments
     `local` and the outbox `waiting`, so the app uploads, finalizes and seals as for its own
     sends. No replay record is written (R1).
  4. After `COMMIT`, delete the directory.

  A record is thus a send made when it is imported: if its conversation was deleted meanwhile,
  the import is a new message in it, as a send from the composer would be.
  A `sealed` import resends the extension's bytes, so the server returns the first answer. A `waiting` import means the extension never POSTed (it POSTs only after `bundle.bin`
  exists), so the app seals afresh. The lock means the two processes never send at once. Why delete at
  import, not when the self copy arrives: once the outbox holds the client id, the
  record's job is done, and a record that outlives its import would be imported again. Accepted
  limit: when the copy came first (step 1), the extension's local media is not kept; the
  attachments download like received ones (S12.3) while the server holds them.
- **S6.22 Save for Later, signed out (retired).** Older builds wrote, signed
  out, `Handoff/saved-<uuid>/record.json`. The extension now offers Read Later
  and Add to Favorites instead, signed in or not, through the App Group's `ShareSaves/` folder
  (docs/decisions.md, "Share sheet: Read Later and Add to Favorites"). The app's share-saves import
  reads the old records with a link into the reading list, whatever their age, and deletes them
  (a note with no link stays); Messages' import leaves `saved-*` alone. `.tmp-*` directories older than 1 hour are deleted (an extension
  killed mid-write).

### Drafts

- **S6.23** A draft is written 1 s after the last keystroke, when the conversation is left, and
  when the app goes to the background; an empty draft deletes the row. Drafts are never written
  per keystroke.
  One the disk refuses is kept in memory and written later (`MessagesEngine+OwedWrites.swift`),
  never over a newer draft or after a send or a delete took it.

## 7. Migrations

- **S7.1** `PlainSQLite`'s `Migrator`, identifiers `m1.initial`, `m2.<name>`, ... Each runs in one
  transaction with `PRAGMA foreign_key_check`, as the layer does. Its bookkeeping table keeps the
  layer's name (`grdb_migrations`); the name is historical and harmless.
- **S7.2** A shipped migration (any build that reached TestFlight) is never edited. Fixes are new
  migrations.
- **S7.3 Write floor.** A sidecar file, `Messages/messages.floor` (4 bytes, an integer), holds
  the lowest schema level a build must know to write the database. It is read before the pool
  opens, because opening runs setup statements that write. A migration that only adds (a table, a
  nullable column, an index) leaves the floor alone, and an older build keeps working: the
  migrator ignores identifiers it does not know (`appliedIdentifiers`). A migration that changes
  meaning (a new required column, a changed enum) is preceded by publishing the new floor by
  durable rename (S3.7), then runs. A build whose known level is below the floor does not open the
  file: Messages shows its unavailable state, browsing is untouched, nothing is written. A crash
  between the floor write and the migration leaves a floor above the schema, which only stops
  older builds, never this one. Test: with a floor one above the build's level, the database
  file, `-wal` and `-shm` are byte-identical (and not created) after the attempt. A missing floor
  file means level 1.
- **S7.4** Every migration runs against the 100k-message fixture (section 16) in under 500 ms on
  the Duo, or it is written to run in batches after open.
- **S7.5** A migration that fails rolls back; Messages is unavailable for this launch and retries
  at the next. Browsing is never blocked.
- **S7.6** `m1.initial` also runs `INSERT INTO message_search(message_search, rank)
  VALUES('secure-delete', 1)` (FTS5 keeps it as a persistent setting).
- **S7.7** The engine's own migrations, beside the spec's (docs/decisions.md): `m2.engine`,
  `m3.groups`, and `m4.trust`: `contact.trust_record` (the whole pin as the engine
  stores it, read back without replaying the list rules; one transaction reads it
  with the settings record and the pending changes, decides, and writes it with its rows and its
  choice, `MessagesEngine+TrustDecide.swift`); `held_commit` (a `commit` row whose
  actor device is not trusted at its queue place waits there, acknowledged, until the actor's list
  or an Accept; later rows of its conversation wait behind it); `message_exclusion` (the accounts
  a sent message left out, with what was sent, for "Not delivered to Ana" and the copy after
  Accept; `copy_client_id` with no `copy_seq` and no `outbox` row is a copy that found no device,
  made again when that account has one, with the later copies whose `outbox` row was never sealed). All three only add, so the write floor stays. `m32.held-room`:
  `held_envelope.membership_version`, the version the envelope names (NULL in older rows: read from
  the header), with its index `held_envelope_on_version`, and indexes for counting:
  `held_envelope_on_conversation (conversation_server_id, reason, sender_account, sender_device)` and
  `held_commit_on_actor (actor_account, conversation_server_id)` count what waits without reading a
  message, and `held_envelope_on_sender` adds `sender_device, client_id` for the check that an
  envelope waits once. `m33.ask-again`: `sent_audience.notify`, `asked_at` (a
  request that waits for its answer) and `answered_at` (the last answer), the index
  `sent_record_on_target`, one on each of the two times, `receive_failure_to_ask` (the failures that
  have a placeholder, so an account without one reads nothing), and the three triggers on `message`
  that end `sent_record` rows. `m34.awaited-photo`: `attachment.later`, `object_n`, `asked_at` and
  `asks`, the index `attachment_on_awaited` over the photos still waited
  for, and `device_can`, what other devices said they take (S12.9); it only adds. `m5.key-notice`:
  `key_notice`, this device's "Ana's identity changed." row in each active conversation shared with
  a contact that moved to `changed`, placed at the conversation's `ingest_seq`; `accepted_at` set
  when the change is accepted (here or through the account's trust choice) settles it. Never sent,
  never in the history log; a Delete drops settled rows and moves a waiting one to the new start.

## 8. Reads

- **S8.1** Every read runs in `writer.read`: one snapshot per closure. A screen's data for one
  frame (a page of bubbles with its reactions, attachments and reply quotes) comes from one
  closure, so it is consistent.
- **S8.2** Rows are decoded with hand-written `init(row:)` by column index, with explicit column
  lists (no `*`), as the layer's records do.
- **S8.3** Only these values cross to the UI: `Sendable` value types. No `Row` or `Database`
  escapes a closure (the layer's debug checks catch it).

## 9. Hot queries, indexes and sizes

Measured on a Mac with SQLite 3.54.0 (the iOS 27.2 SDK's version) on a fixture of 500
conversations, 200 contacts, 100,000 messages (10,000 in one conversation; bodies 77 characters
on average), 20,000 reactions and 10,000 attachments. Device budgets are about 5x the Mac
numbers, rounded up; the device proof replaces them.

| Query | SQL (shape) | Plan (asserted with `EXPLAIN QUERY PLAN`) | Mac | Device budget, p95 |
|---|---|---|---|---|
| Pinned row | `... FROM conversation c LEFT JOIN message m ON m.id = c.preview_message_id WHERE c.pin_order IS NOT NULL ORDER BY c.pin_order` | `conversation_on_pin` | 0.7 ms (first, cold) | 3 ms |
| Conversation list | `... WHERE c.state = 0 AND c.pin_order IS NULL ORDER BY c.last_activity_at DESC LIMIT 100`, preview joined by primary key | `SEARCH c USING INDEX conversation_on_list`, no temp b-tree | 0.07 ms | 2 ms |
| Unread caption | S6.11's `SUM` over `conversation WHERE state = 0` | `conversation_on_list` | 0.05 ms | 1 ms |
| Open conversation | `... FROM message WHERE conversation_id = ? ORDER BY sort_key DESC LIMIT 200` | `message_on_conversation_sort`, no temp b-tree | 0.3 ms | 3 ms |
| Older page | `... AND sort_key < ? ORDER BY sort_key DESC LIMIT 200` | same | 0.1 ms | 2 ms |
| Reactions, attachments of a page | `... WHERE message_id IN (<page ids>)` | primary key / `attachment_on_message` | 0.07 ms each | 1 ms each |
| Search | section 10 | FTS5 `MATCH`, then primary keys | 0.3 ms | 30 ms |
| Ingest duplicate check (R1), own-message match (S6.18) | `replay` primary key equality; `message_on_client` equality | primary key; unique index | 0.01 ms | 0.1 ms |
| Next mention | `... WHERE conversation_id = ? AND mentions_me = 1 AND sort_key > ? ORDER BY sort_key LIMIT 1` | `message_on_mentions` (covering) | 0.01 ms | 0.5 ms |
| Ingest batch, 100 text messages | inserts plus FTS triggers, one transaction | | 0.7 ms (no `fsync`) | 50 ms with `fsync` |

Rules:

- **S9.1** `conversationOpenMs` (150) and `messagesOpenMs` (150) are the gates; the database's
  share of each is under 10 ms on the Duo, measured by the `storage.read` signpost interval.
- **S9.2** A test runs `EXPLAIN QUERY PLAN` on every query in this table against the migrated
  fixture and fails on `SCAN message`, `SCAN conversation` (except the caption, which reads one
  index range), or `USE TEMP B-TREE FOR ORDER BY`.
- **S9.3** Pages: 200 messages a page; the list loads its first 100 rows,
  then the rest.
- **S9.4** Foreign keys that cascade or set NULL have an index on the child column
  (`message_on_reply_to`, `draft_on_reply_to`, `attachment_on_message`, `outbox_on_message`,
  `queue_hold_on_attachment`, `member_on_contact`, and primary keys), so deleting a message or an
  attachment never scans a table. S9.2's gate includes `EXPLAIN QUERY PLAN` of `DELETE FROM message
  WHERE id = ?` and `DELETE FROM attachment WHERE id = ?` (no `SCAN` of any child table). Contacts are never deleted while
  referenced (a blocked contact keeps its row).

**Sizes** (same fixture, after a TRUNCATE checkpoint): 38 MB, about 400 bytes a message.

| Object | MB | Share |
|---|---|---|
| `message` | 14.6 | 38 % |
| `message_search` (data and docsize) | 15.2 | 40 % |
| `message_on_client` | 3.1 | 8 % |
| `message_on_conversation_sort` | 1.5 | 4 % |
| everything else | 3.6 | 10 % |

A heavy user (100 messages a day for 5 years, about 180k messages) is about 70 MB plus
attachments. Attachments dominate.

## 10. Search

- **S10.1 Tokenizer: `unicode61 remove_diacritics 2`, prefix indexes `1 2 3`.** The same
  tokenizer as Plain's history, tab and reading-list indexes, so one query builder
  (`OpenTabSearch`'s word rules in `BrowserCore`) serves all of them. Case and Latin accents fold
  ("cancion" finds "canción"), which matters for the Spanish and English this alpha is used in.
  - Rejected, `trigram` (`remove_diacritics 1`, SQLite 3.45 and later): it finds substrings and
    works for Chinese and Japanese, but its index is about 3 times larger, it cannot match fewer
    than 3 characters, and chat search is by word. Accepted limit: in scripts written without
    spaces (Chinese, Japanese, Thai), a search matches only the start of a run of text. Emoji are
    not searchable.
  - Rejected, `porter`: English-only stemming, wrong for Spanish.
- **S10.2 Indexed text:** `body`, `card_title`, `card_caption`, `card_author`. Not edit history,
  not names of people (the people search is a separate query on `contact`).
- **S10.3 Query.** The user's text is cut into words with the tokenizer's rules; each word becomes
  a quoted phrase, the last one a prefix: `"hola" "canc"*`. Raw user text never reaches `MATCH`.

  ```sql
  SELECT m.id, m.conversation_id, m.sort_key
  FROM message_search s
  JOIN message m ON m.id = s.rowid
  JOIN conversation c ON c.id = m.conversation_id
  JOIN contact a ON a.id = m.author_id
  WHERE message_search MATCH ? AND c.state = 0 AND a.state <> 2
  ORDER BY s.rowid DESC LIMIT 50
  ```

  Newest first (rowid is local insertion order). Requests (state 1) and messages by blocked
  contacts (state 2), in any conversation, are not searched; a test blocks an author after their
  messages were indexed. Inside one conversation, the same query adds `AND m.conversation_id = ?`.
- **S10.4 Deleted means gone from the file.** FTS5 `secure-delete` (S7.6) plus
  `secure_delete = ON` (S4.3) remove an unsent or deleted message's text from the database file.
  After a conversation was deleted, here or on another device, the engine runs
  `checkpoint(.truncate)` within 5 s, beside the deletion; a `SQLITE_BUSY` answer (a reader holds
  an old snapshot) is tried again (`FixedChoices.messagesLogWipeWaits`). Checked on a Mac with this schema: with both settings, an unsent
  message's unique word was found 0 times in the file after the checkpoint; with both off it was
  still there twice. Test: the same, in `swift test`, for unsend, conversation delete and edit
  (the old text of an edit stays only in `message_edit`, by design: "history on tap").
- **S10.5** Integrity: `INSERT INTO message_search(message_search, rank) VALUES('integrity-check',
  1)` passes after every scenario in the test suite.

## 11. Backup, restore, corruption and leaving

### Backup

The database and stored attachments are in device backups. Keys are not: device keys
and the session token are this-device-only Keychain items.

### At every open: the device binding check

- **S11.1** After open, the engine reads the device signing key from the Keychain and compares
  SHA-256 of its public key with `account.device_key_hash`.
  - **Match:** normal. Own prekeys whose private key is missing from the Keychain (a restore onto
    the same iPhone from a backup older than a rotation) are set to state 2. Outbox items in
    state `waiting` or `ready` whose files in `Outgoing/` are missing (that folder is not backed
    up) are deleted and, for kind `message`, their messages marked failed (unless unsent, state 4): nothing of theirs was sent, since a POST
    needs a `sealed` bundle. `sealed` items keep their bundle (it is in the database) and resend
    the same bytes.
  - **Another account.** Every sign-in answer carries the account id. If it is not
    `account.account_id`, this database belongs to someone else: the engine runs S11.6 steps 1 to
    4 for the old account as a sign-out, then deletes the marker and publishes `session` as
    signed in with the next generation. There is no server call and no token deletion: the old
    token is gone, and the token in the Keychain is the new account's. Only then does it create
    anything for the new one. A rebind happens only for the same account.
  - **Missing or different** (restored onto another iPhone, or the Keychain was reset), **or the
    device signs in again after its session ended** (a revoked or expired session, a server
    restore; the session is then unbound, and the old device id never binds again, D16): the
    file's history is kept and the device is **rebound**. Before the rebind commits, the engine
    deletes the old device key and prekeys from the Keychain, and the list shows "Some messages
    could not be delivered." once when the session had ended (what waited in the old queue is
    gone). Every `held_envelope` row is dropped in the rebind transaction ("This message
    couldn't be opened."; their queue positions mean nothing in the new queue; accepted limit).
    Handoff records of the ended session are imported first, as failed messages ("Not
    Delivered", Retry), never resent: their bundles were sealed by the old device. Queued
    reports (`report_outbox`) are signed again by the new device key, same `report_id` and
    evidence; if the old one had already arrived, the server answers `report_conflict` and the
    row is deleted. The enrollment list drops the old `device_id` (protocol §5 "Returning"). The order after
    sign-in is: read the own list, enroll, re-send blocks (wire §8), then push registration, the
    stream and the queue. The engine registers new device keys (protocol,
    auth), then in one transaction: sets the new `device_id`, `device_key_hash`,
    `queue_committed = 0`, `queue_acked = 0`; deletes `own_prekey` and `queue_hold`; with
    it the queue's count rises (S6.7); deletes every outbox row in state `accepted` (an edit or reaction the server took whose own
    envelope went with the old queue: the pending drawing goes, the effect may be missing on this
    phone, and it is never sent again; limit L4); deletes
    every other outbox item; for one of kind `message`, its message is marked failed ("Not
    Delivered", Retry with a new client id), except a message already unsent, which goes
    with its item: its words are never sealed again (S6.15). An item of another kind (an edit, reaction, unsend, receipt or
    control not yet answered) is dropped and changes nothing stored: its target keeps its
    state, and the pending drawing goes. Why not resend them: the old bundles are signed by the old device key,
    and the server's duplicate key includes the sender device. Accepted limit: if such a message
    had in fact gone before the restore, the user's Retry delivers it a second time; the app
    cannot know.

    **A stop between the server's enrollment and the local commit** neither orphans the new device
    nor enrolls twice. `session.json` holds the new device id, the `Idempotency-Key` and the public
    prekeys before the request leaves; nothing is sent that could not be saved. When the server's
    list already holds that id with this phone's key, the earlier request landed, and only the local
    rebind is left. After a final refusal the next try is a new device. The ids the phone had
    before stay in the file (`retiringDevices`, at most `FixedChoices.messagesRetiringDevices`), the
    first of them written before its device key is written over, and every new list leaves them out:
    the server refuses an enrollment in which the session's own device stays. They go once the new
    device is in the store. One goes earlier when the account's list reached the version it was sent
    for without it, so a late request cannot bring it in any more.
- **S11.2** The restored phone shows its full history and is a new device to friends (Backup restore).
- **S11.3 Accepted limits.** A restore onto the same iPhone (keys restored with it) loses messages
  that arrived between the backup and the restore: the server deleted them on acknowledgement.
  Its older replay table means a server that kept those envelopes could deliver them again; they
  are genuine messages from their senders, shown once more.

### Corruption

- **S11.4** Only `SQLITE_CORRUPT` and `SQLITE_NOTADB` say that the database is damaged. After any
  other failure (the file or the Keychain cannot be read, the disk is full, the phone is locked)
  nothing is deleted and Plain tries again. `StoreRecovery.step` is the one place that decides, from
  evidence alone.
  1. **It does not open** with one of the two codes: a repair (`REINDEX`, then
     `INSERT INTO message_search(message_search) VALUES('rebuild')`), then a second look. Opens: it is
     used, and nothing is lost. The same two codes again: the reset, in the same launch, unless
     another failure (a full disk, a busy file) cut the repair short: then Plain waits. A database
     without an account row under a session that enrolled one (an empty or a missing file) is reset
     at once.
  2. **It opens, and a page inside is damaged.** Only three steps count, because the account stands
     still without them: storing what the queue brought, with the look at what it already holds; the
     outbox's writes, with the look for what is due; and the write that gives the store to a new
     device (S11.1). A history that cannot be read counts for nothing. The step is noted in
     `store-check`, for the device it was met under. The next launch repairs and checks with
     `integrity_check`: `quick_check` passes over an index with a wrong entry, and fails on a search
     index that a rebuild cures. A repair cures wrong entries; it cannot cure an index page that is
     overwritten whole. Well: the note goes. Not well: the note says so, and the
     store is used as before. If the same kind of step fails on it again, in that launch or a later
     one, the next launch repairs and checks once more, and resets if the fault is still there. So a
     first repair and the reset are always a launch apart. A step that goes through whole, its look
     and its write, removes its note.
  3. **The reset** runs inside the lifecycle gate, at most once a launch. Each step can run again:
     1. write the marker `store-reset`. While it is there, or cannot be read,
        `MessagesStore.open(directory:)` refuses every caller;
     2. set the device id aside in `session.json` (S11.1), no longer enrolled;
     3. delete the prekeys and then the device key from the Keychain, so that no envelope sealed to
        them can be opened again: the lost replay table cannot let an old one in;
     4. delete the database, `Attachments` (unfinished downloads too), `scratch`, `Transfers` and the
        extensions' trust snapshot. A damaged file holds plaintext and is not kept;
     5. delete `store-check`, then the marker.

     A marker that is still there at a launch, or at a return to Plain, is finished first. Then the
     ordinary enrollment makes a new device in a list without the old one, and the account's log and
     records bring back what they hold. The sign-in, the account key, the own name and photo and the
     help chat's log stay. A full erase removes the note and the marker before it counts as done.

  Messages show as setting up during a repair or a reset, and Plain says nothing afterwards.

### Disk full

- **S11.5** `SQLITE_FULL`, or a failed local attachment write, rolls the batch back; nothing is
  acknowledged; receiving pauses until the next foreground or 60 s, sends stay queued. Only an
  error about the row's own values files the row as failed (api §6 "Rows that fail"). The UI
  names the cause (string: D11).

### Sign Out and Delete Account

- **S11.6** The App Group holds `Messages/session`, published by durable rename (S3.7): signed in
  or out, and a generation that grows at every sign-in and sign-out. The Share extension reads it
  before writing a record and puts the generation in the record (S6.20); the app imports only
  records of the current generation. A signed-in session the server ended ("Sign in again") or
  an account it banned is written as `ended` (`sign_in_again`, `banned`) under the same
  generation, so saved records wait for the account; a lifted ban clears it. The Share extension
  that hears `session_invalid` or `account_banned` itself publishes `Messages/session-ended`
  (generation, the token's SHA-256, which end); it stops offering to send, and the app asks the
  server at its next activation, takes that answer, and deletes the mark (docs/decisions.md,
  "Share sheet: the session's end"). Sign Out and Delete Account run, in order, each step
  finishing before the next:
  1. Publish the marker `Messages.deleting` by durable rename. It names the operation (`signOut`
     or `deleteAccount`) and holds what the later steps need once the database is gone: the
     account id, the handle, this device's id, the account's passkey credential ids (to report them
     unknown after Delete Account, auth §5.1), and, for Sign Out with the account key present and another device remaining,
     the signed device list without this device.
  2. Publish `session` as signed out with the next generation. From here no new record is
     importable.
  3. Stop the engine; `close` the pool and wait until every connection is closed.
  4. Delete from the Keychain every this-device-only item except the session token: the device
     key, a pending device key, the prekeys, the push secret and the snapshot key; delete
     `Library/Application Support/Messages/`, `Library/Caches/Messages/` and every App Group
     `Messages/` entry except `session` and `auth.lock`. Local plaintext is gone here, online or not.
  5. The server call named in the marker, with the session token, which is kept until now for
     this call only, retried at each launch and foreground while offline. Sign Out: publish the
     marker's device list, if it holds one (wire §4; any 4xx counts as done: the list moved on,
     and the server signs the device out anyway), then `POST /v1/auth/sign-out`; idempotent, and
     a rejected token (401) counts as done (the session and its device are gone either way).
     Nothing else does: no answer, 426, 429 and 5xx keep the token pending. Delete
     Account: done only on the server's `200` (auth §8), which a repeat with the same token also
     gets once the account is deleted. `reauth_required` (the grant aged while offline) shows the
     system sheet and retries. `session_invalid` means the deletion is not confirmed and the token is
     dead (the server keeps the hash that makes a repeat confirm for 35 days; once the marker
     is older than that, `session_invalid` proves nothing, and the attempt ends as below): the
     marker stays and Messages asks the user to sign in to finish (string: D11). Only a
     sign-in whose account id equals the marker's may continue: the app re-authenticates and
     deletes. A sign-in to any other account, or one that finds no account (`no_account`,
     `passkey_unknown`), ends the attempt: the marker is deleted, the app
     says once that it could not confirm @handle was deleted (string: D11), and goes on with the
     new account (accepted limit).
  6. Delete the session token from the Keychain; for Delete Account also the account key
     (protocol §4 rule 4); then the marker.

  At launch, before anything else touches Messages, a present marker means the remaining steps
  run (each is safe to repeat), off the main thread. Accepted limit: a Share extension that read
  `session` before step 2 can complete one send with the token until step 5 revokes it. Test: a
  child process killed after each step (section 16) leaves no message file and no importable
  record once the next launch finishes, and the server call is made once it is online.

### A damaged session file or remembered Sign Out

- **S11.7** `session.json` and `pending-signout-intent` are damaged when they were read whole and name
  no account (the second: or no token). A file that names one and still does not decode is from a
  newer Plain and is left alone; so is everything while a file or the Keychain cannot be read. At
  the third launch in a row that finds the damage (`FixedChoices.damagedLedgerRecoveryAttempts`; one
  that cannot read the file does not count, and does not end the row) `SessionRecovery` decides,
  from evidence alone:
  - **`session.json`, and the store is this device's:** its `account` row is whole, names the account
    of its `self_contact_id`, and carries the hash of the device key in the Keychain. The file is
    written again from the row as an ended session, whose token id names no token. The token goes to
    the vault first, under no account, and leaves the session's Keychain item. The history shows,
    nothing is sent, and the person signs in again; unsent messages go then.
  - **`session.json` in any other sure case,** also when a Sign Out or an erase was under way: the
    keys a scan brought are deleted, `pending-folder-erase` is written, the file goes, and the
    ordinary erase of a folder without a session does the rest.
  - **The remembered Sign Out:** finished for the session that is surely here, removed when there
    surely is none.

## 12. Attachments

### States

| From | Event | To |
|---|---|---|
| (incoming row) | message committed | remote (0) |
| remote, failed | download starts | downloading (1) |
| downloading | SHA-256 checks, decrypted, installed (S12.2) | stored (2) |
| downloading | transient error | remote (0); `attempts + 1`, retried with backoff |
| downloading | object gone, or hash mismatch | failed (3), terminal |
| stored | file found missing, before `expires_at` | remote (0) |
| stored | file found missing, at or after `expires_at` | expired (4) |
| remote, failed, stored without file | `now >= expires_at` | expired (4); `key` NULL ("No longer available"); not a photo still awaited, and one with `later` keeps its key (S12.8) |
| any incoming | message unsent or deleted | deleted (5); file removed by S12.5 |
| (outgoing row) | picked | local (10) |
| local | reserve and PUT start | uploading (11) |
| uploading | transient error | local (10); this row's `attempts + 1`, retried with backoff, and not before the server's `Retry-After` (`engine_value` `uploads.reserve-waits`) |
| uploading | `finalize` succeeds | finalized (12) |
| finalized | `expires_at` within `messagesUploadedObjectMargin` before the message's body is written | local (10), and uploaded again |
| finalized | message accepted | stored (2) when its file is installed in `Attachments/`, else remote (0) (S12.4) |
| local, uploading | user cancels or message deleted | cancelled (14); file removed by S12.5 |

- **S12.1** `expires_at` is the server's own deletion time for the object (D13): from the sealed
  attachment reference, replaced by the download answer's value when one arrives, minus 1 hour of
  margin against the deletion job running early. The key stays in the row until `expires_at`, so a
  stored file that goes missing can be fetched again while the object exists; at `expires_at` the
  key is set to NULL.
- **S12.2 Install.** Downloaded files are stored decrypted (the database is too) under
  `Attachments/<first 2 hex of name>/<name>`, where `name` is 32 random hex characters. Install is:
  write `<name>.tmp`, `fsync` it, rename to `<name>`, `fsync` the directory; only then does the
  row commit `stored` (the entry was acknowledged before, its `remote` row holding the ref, S6.4). A crash before the
  commit leaves a file with no row, which S13.1 deletes once it is an hour old; the engine keeps an
  in-memory set of names being installed, which S13.1 never deletes.
- **S12.3** At most 3 downloads at once. Photos and videos up to 25 MiB load
  on arrival on any network, after their batch commits (as card pictures do; the acknowledgement
  does not wait for them, S6.4); larger videos and every file load on a tap. The
  newest three larger videos of the chat on screen (`messagesOpenChatVideos`) load by themselves too,
  while Plain is in front and the network is free (`NetworkPath.isFree`: no cellular, no hotspot, no
  Low Data Mode). They stop, back to `remote`, when the chat is left, Plain leaves the screen or the
  network changes; a tap makes a load the person's own, which never stops for that. Their request itself
  refuses cellular, hotspots and Low Data Mode, for the moment before Plain hears of a change. One that
  fails tries again on `messagesTransferRetries`, then waits for a tap. They ask iOS for
  its opportunistic room, so a nearly full phone takes none. A load that
  fails for the network goes back to `remote` and, if it loads by itself, retries on
  `messagesTransferRetries`; a tap asks again at any time. Outgoing files live in
  `Attachments/Outgoing/` (`file_name` "Outgoing/<name>") from the pick until the message is
  unsent or deleted; on acceptance the finalized row becomes `stored` in place (S12.4 without the
  copy).
- **S12.4 Sent media is kept.** (Not for a message already unsent, state 4: its acceptance fills
  delivery fields only, its attachment rows stay `deleted`, nothing is installed, and any copy
  already made is removed by S12.5.) Acceptance acts once per attachment: only on rows still in an outgoing state (10 to 12); a row already accepted keeps its state and file, so the second of answer and copy changes nothing. When a message is accepted (by its POST answer, `id_reused` or
  its self copy), each outgoing attachment's sent file (the compressed one that was uploaded) is
  **copied** from `Outgoing/` into `Attachments/` with S12.2's install steps, and then, in the same
  transaction that marks the message sent, the row commits `stored` (2) with the new `file_name`.
  When the source is missing (a restore: `Outgoing/` is not backed up), the row commits `remote`
  (0) with its server id, key and `expires_at`, and downloads like a received attachment; a missing
  file never holds up the acceptance. The
  `Outgoing/` file is deleted only after that commit, by S13.1, which deletes `Outgoing/` files no
  row references. A crash at any point leaves either the old reference (and the copy as an orphan)
  or the new one (and the source as an orphan); both are swept. So what the user sent is in device
  backups, like what they received.
- **S12.5 Deleted files.** A row in state `deleted` or `cancelled` with a `file_name` is pending
  file removal: after the commit that set the state, and again at each launch and maintenance run,
  the engine deletes the file and then sets `file_name` to NULL. Unsent plaintext never outlives a
  crash.

- **S12.6 Objects on their way down** are sealed files in `Attachments/Incoming/`, named by the
  row and the object's server id, excluded from the device's backup. A cut, a relaunch or leaving
  the chat keeps the file, and the next try asks only for the rest (api §9). It is deleted once the
  row is `stored`, `failed`, `expired` or gone. One that is not being fetched or opened also goes
  after `messagesIncomingKeep` without a new byte, and, the oldest first, past
  `messagesIncomingMaxBytes` or `messagesIncomingMaxFiles`. A try that gets `messagesDownloadStep`
  further than any before starts the `messagesTransferRetries` ladder over, so the ladder ends only a
  load that gets nowhere. After a relaunch it counts from what is here: a server that never sends a
  rest then gets one more ladder at most. Where the folder can't be excluded from the backup, no part
  is kept and each try starts from zero.
- **S12.7 Objects on their way up in parts** are sealed files in `Attachments/Sending/`, named by
  the row and the object's server id, excluded from the device's backup. A sealing key is used once,
  so every part is read from this file. One transaction gives the staged file its name there and
  stores `server_id`, `key`, `sha256` and the plaintext's `byte_size` on the row, before the first
  part leaves, and the upload's end as the row's `expires_at`; a transaction that fails leaves the
  staged file, which is kept again and never sealed again. The object's length follows from
  `byte_size`. Its size is checked at each try and its hash once per launch; a missing or damaged
  one is replaced under a fresh key. It is deleted once no outgoing row in state 10 or 11 names its
  server id. The upload is given up (its values leave the row, the file goes, the server gets one
  `DELETE`) once its end has passed while its message is "Not Delivered" or waits for an accept or a
  friend's keys, or when another item needs its place (api §9 "Places"); one that still has tries
  asks the server instead. A restored phone has the row and not the file: what the server has whole
  is finalized, anything else replaced. A store that is made again starts with no upload: the folder
  goes with it, and the server ends what it had. Where the folder can't be excluded from the backup,
  the object goes up whole. Engine migration `m30.upload-parts` adds `whole_cut` (a whole upload was
  cut), `replaced` (how often the upload was replaced) and the table `upload_end`: the server ids of
  uploads that ended before they were finalized, which triggers write when such a row is deleted or
  gets another server id. It only adds, so the write floor stays.
- **S12.8 A photo that comes later** (protocol §9) is a row with `later` = 1. It is awaited while
  `object_n` = 0, `auto` = 0 and it is not stored: the chat keeps its place with the stand-in, and
  nothing loads it, neither its arrival nor a tap. It is not in the gallery. No time and no answer of the
  server ends it: its `expires_at` is provisional. The edit that names its object sets `server_id`,
  `expires_at`, `object_n`, `state` 0 and `auto` 1 in one transaction, and from there it is a photo
  like any other (S12.1, S12.3). A load that runs then ends without a word in the row, and the row
  loads again after it; what is here of the same object is kept. Its key stays when it expires,
  since a higher `n` can name another object. An edit before its message waits in `pending_effect`,
  also behind a message that could not be opened. Its record leaves the history log with the
  message, also when that goes before it came here.
  Since an edit can be lost, a chat that opens, or shows when Plain comes back, asks the server for
  the first id: at once, then on `messagesAwaitedAskGaps`, for at most `messagesAwaitedAskAtOnce`
  photos, the longest unasked first and of those the newest, until `messagesAwaitedAskFor` after the message. A question that did not
  reach the server does not count. An object that is there loads (`auto` 1); if the load finds it
  gone, the photo is awaited again. Wrong bytes set `failed`, and only an edit asks again.
- **S12.9 What a device takes** (protocol §9, `can`): `device_can` has a row per device that said so
  or stopped saying so, with the time of each. A row goes when its device leaves the account's list.
  `engine_value` `can.told` holds what this device last told the account's others, when the server
  took it, and to which: one that could not be reached is told once it is back. The word is no row
  of the outbox: it goes beside it, only while nothing there is due or waits for its next try, and
  the next send cuts it off and waits for none of it. Each try first notes `can.rest`: none follows
  for `messagesAbilityRetry` or the longer time the server named, across relaunches, and a chat that
  could not carry it gives way to another. One cut off after the server took it is said again, which
  changes nothing. A `sync` `can` an earlier build left in the outbox goes without a request when
  its turn comes, before what stands behind it.

## 13. Maintenance

Daily, at idle while the app is in the foreground, or in a `BGProcessingTask`. Each step deletes in
chunks of 500 rows per write transaction, so no write blocks the writer for long.

| Step | Rule |
|---|---|
| S13.1 Files | Files in `Attachments/` or `Outgoing/` that no `attachment.file_name` references, older than 1 hour and not being installed, deleted; `.tmp` files older than 1 hour deleted; S12.5's pending removals; files in `Attachments/Sending/` by S12.7 |
| S13.2 Replay records | `DELETE FROM replay WHERE sent_at < now − 213 days − 10 minutes`. Safe because no device takes timestamps more than 213 days behind (protocol §11: 30 days of accepted age, 182 in the queue, 1 of margin), and a handoff record that old is never imported (S6.21), so a deleted record can never be needed, but for one whose envelope waits in `held_envelope`, where no age is checked again: that one stays. The engine deletes none yet, which is as safe |
| S13.3 Parked effects, failure records, unanswered sends | `outbox.unanswered` records older than 213 days dropped; `pending_effect` parked longer than 213 days ago deleted (its target can no longer arrive), but for one in a conversation with a `held_envelope`, which may be its target; `receive_failure` rows older than 213 days may go, and the engine keeps them |
| S13.4 Evidence | `message_evidence` past `keep_until` deleted |
| S13.5 Attachments | `remote` and `failed` past `expires_at` become `expired`, but for a photo still awaited (S12.8) |
| S13.6 Outbox | items whose client id is older than 30 days become `expired` (S6.15), but for a message that never left a chat of two (S6.14); an `accepted` edit or reaction whose own envelope never came (its queue row expired) is deleted then, with its pending drawing (limit L4) |
| S13.7 Holds | none expire on time alone; a hold ends when its attachment is stored, terminal, or past `expires_at` (S6.4, S12.1) |
| S13.8 Own prekeys | The private key is deleted from the Keychain, and the row set to state 2, once every queue number up to its `watermark` is at or below `queue_committed`; with long keeping also once the queue was read to its end an hour after its window; and 30 days (182 with long keeping) and 1 hour after its `not_after` at the latest (protocol §7 rule 6). Rows in state 2 are removed after `delete_by` |
| S13.11 Held and sent | `held_envelope` rows are cleaned up by age only while their conversation is not here (S6.1); `sent_record` rows (and their audience) older than 7 days deleted, at each connect, 200 in a write |
| S13.9 Handoff | as S6.22 |
| S13.10 SQLite | Through `writeWithoutTransaction`: `PRAGMA optimize`; `checkpoint(.truncate)` (S10.4); `VACUUM` only when free pages exceed 25 % and 8 MB, in a `BGProcessingTask` with the phone charging (it needs twice the space and holds the writer). FTS5 `optimize` once a week, in a `write` |

## 14. Failure handling

| Failure | What happens | Lost |
|---|---|---|
| Crash before a batch's `COMMIT` | Rolled back; nothing acknowledged; redelivered | nothing |
| Crash between `COMMIT` and acknowledgement | Redelivered; every entry is a replay (S6.5) | nothing |
| OS crash right after acknowledgement | `synchronous = FULL` kept the commit | nothing |
| Sudden power loss within seconds of an acknowledgement | Accepted limit: Apple's `fsync` does not flush the drive cache (`F_FULLFSYNC` is not used, for its cost per commit) | that batch, rarely |
| Crash after sealing, before or during the POST | The same bundle bytes are resent (S6.14) | nothing |
| Crash between the import transaction and deleting a handoff directory | The next import finds the client id and only deletes it (S6.21) | nothing |
| Extension killed mid-write of a handoff record | `.tmp-*` directory, never imported, swept after 1 hour; the user saw no "Sent" | that share (the extension never reported it sent) |
| Edit, reaction or unsend before its target | Parked, applied with the target (S6.5) | nothing |
| Required attachment download fails | Held and retried until stored, gone, or expired (S6.4) | nothing the server still has |
| Migration fails | Rolled back; Messages unavailable this launch (S7.5) | nothing |
| Newer schema than the build (TestFlight rollback) | Not opened (S7.3) | nothing |
| Corrupt search index | Rebuilt while its pages can be read (S11.4); else as the next row | nothing |
| Corrupt database | Repaired; else keys retired, deleted and enrolled again (S11.4) | after a reset: what the account does not hold (unsent messages, drafts, photos and files past the server's 30 days, messages waiting for the old device) |
| Damaged `session.json` | Written again as an ended session, or the folder is erased (S11.7) | nothing for the person whose store it surely is; else as after a Sign Out |
| Damaged remembered Sign Out | Finished for the session that is here (S11.7) | as the Sign Out asked |
| Forged envelope reusing a real client id | Refused before any replay record (S6.5) | nothing |
| Share extension still running during import | The app cannot take the record's lock and leaves it for the next foreground (S6.20, S6.21) | nothing |
| Crash between unsend's commit and the file deletion | S12.5 deletes it at the next launch | nothing kept |
| Sign Out offline | Local data deleted at once; the server call retried (S11.6) | nothing |
| Disk full | Rolled back, paused (S11.5) | nothing |
| Restored onto another iPhone | Rebound (S11.1); unaccepted sends marked failed | nothing shown as sent |
| Memory warning | `releaseMemory()` (S4.7) | nothing |
| Reader holds an old snapshot during a TRUNCATE checkpoint | `SQLITE_BUSY`; tried again within 5 s (S10.4) | nothing |

## 15. Limits

| Limit | Value | Where |
|---|---|---|
| Writers | 1 process, 1 connection | S4.5 |
| Readers | 2 | S4.2 |
| Batch | 100 entries or 4 MB decrypted | S6.2 |
| Writer time per batch, Duo | under 50 ms for 100 text messages | S6.2 |
| Page | 200 messages | S9.3 |
| List first load | 100 conversations | S9.3 |
| Search results | 50 | S10.3 |
| Replay records, failure records | at least 213 days by sender time, plus 10 minutes | S13.2, S13.3 |
| Parked effects | 213 days after they were parked, longer beside a held envelope | S13.3 |
| Held envelopes | until their device is known or their change accepted; the limits of S6.1 | S6.1 |
| Sent records for resends | 7 days | S13.11 |
| Evidence | 30 days | S13.4 |
| Tries without an answer | 6 tries and 10 minutes, again at each connect for 24 h | S6.15 |
| Concurrent sends | 1 | S6.16 |
| Concurrent downloads | 3 | S12.3 |
| Trust snapshot | 1 MB | S6.19 |
| Handoff `.tmp` age | 1 hour | S6.22 |
| Draft write delay | 1 s | S6.23 |
| Migration time on the 100k fixture | 500 ms | S7.4 |

All values go to `FixedChoices` (`MessagesRules`) with these reasons.

## 16. Tests and fixtures

`swift test` (Storage, macOS), on a temporary file database, never in-memory for the cases that
need WAL or `fsync` behavior:

- **Fixture:** the section 9 fixture, generated by a seeded generator in the test target (not a
  checked-in file), migrated through `m1.initial`. Sizes and plans are asserted from it.
- **Schema:** `sqlite_master` after `m1.initial` equals a checked-in golden; `PRAGMA
  foreign_key_check` and FTS `integrity-check` pass; pragmas of S4.3 read back.
- **Plans:** S9.2.
- **Ingest:** a scripted queue with duplicates, out-of-order effects, an entry needing a network
  fetch in the middle of a page (prefix commit), an undecryptable entry and a refused entry; then
  the counter invariant (S6.9), the one-outcome rule (S6.5), effect ordering and unsend erasure (S6.6) and the acknowledgement floor (S6.8).
  Every crash point is tested twice: by a thrown error (the rollback path) and by a real process
  death: the test launches a helper process (`swift test` builds it as a test-only executable
  target) that opens the database, runs the scenario to a named barrier and is killed with
  `SIGKILL`; the test then reopens the files and checks them. Crash points: before `COMMIT`; after
  `COMMIT` before acknowledgement; after sealing before the POST; each step of S6.21, S11.4 and
  S11.6. No duplicate rows, no lost rows.
- **Outbox:** each row of S6.15; an answer for a row already gone changes nothing (R3); own copy and answer in both orders, for every kind (S6.18); retries send byte-identical bundles; ordering per conversation.
- **Handoff:** import with a crash injected after each step of S6.21; lock and generation checks (a record whose lock is held is left alone; a killed holder frees it); a self copy that arrives
  before the import; `.tmp-*` sweep.
- **Secure delete:** S10.4.
- **Write floor:** S7.3.
- **Binding:** S11.1 for match, missing and different keys, and missing `Outgoing/` files.
- **Attachments:** each row of the section 12 table; install crash before the commit; S12.4 and S12.5 with a process death between each step.
- **Maintenance:** each row of section 13 at its boundary (one millisecond before and after).
- **Change events:** commit order, none for a rolled-back write (S6.10).
- **Unread:** S6.11 and S6.12: a summary counting messages not yet stored locally, a partial local read, a full local read, a read on another device, an omitted conversation, new arrivals, and a summary answered after a local read, in every order.
- **Handoff race:** a self copy committed between import steps 1 and 3 (S6.21).
- **Invariants (I1 to I5):** after every step of every scenario here: no message row has a `seq` ≤ `cleared_seq`; no state-4 row has content; and deleting all outbox rows, then replaying the remaining queue, gives the same stored content. Scenarios: the same own edit, reaction and message copy delivered twice, the second with a new `seq` and queue number, before and after the answer, and after the outbox row is gone (one effect, one history row); a copy of a message deleted with its conversation, delivered late with a higher `seq` (nothing); a `sealed` send whose conversation is deleted, then its answer, then its copy (nothing); an answer with a `seq` ≤ `cleared_seq` (row deleted); a `sync` deletion on device B while B's own send at a lower `seq` is unanswered; an expired send retried under a new client id, then the old id's copy (one bubble); a handoff record imported after its message was deleted, after its copy was discarded by the gate, and after a crash between commit and directory removal (nothing returns); a `resend` for a placeholder deleted with its conversation; two devices that process the same rows, one of them the sender of each edit, end with equal content; an edit held on one device and released after a later edit (same text and count, L5), and a `text` edit held while a later `card_data` edit applies (the text edit still applies); a rebind with a pending edit and reaction (their targets keep their state); an unsent message through a refusal, an expiry and a rebind (still state 4, no Retry); a consumed message's ciphertext redelivered after its prekey is deleted (no placeholder); an undecryptable copy of this device's own handoff send, then the import (the message is imported); a send, a rebind, the conversation deleted, then the old device's copy redelivered undecryptable (no placeholder); a deleted message's ciphertext redelivered after 213 days and maintenance (no placeholder); a placeholder deleted with its conversation, then the same ciphertext and a `resend` (no placeholder, nothing stored), and a forged row in another conversation claiming a real message's sender and client id, deleted, then the real message (stored), and the same with the real message undecryptable in its own conversation (it gets its placeholder and its resend); an edit of a message that is still a placeholder, then its `resend` (the edit applies after the fill); answer then copy for a media send after `Outgoing/` was swept (the attachment stays `stored`); a `sealed` edit whose target is unsent, then `prekey_stale` (the item is deleted); an undecryptable row at a `seq` ≤ `cleared_seq` (no placeholder); an undecryptable edit, a later edit, then the first one's `resend` (applied as an effect at its own `seq`, the placeholder gone); a held edit, then an unsend of its target (the held row is deleted); an edit's `sent_record` after its target is unsent and after its conversation is deleted (gone, S10.4); an own edit accepted, the message unsent locally before the edit's copy, then both copies (the unsent row equals the other device's).
- **Restore:** a `sealed` media send accepted after a restore with `Outgoing/` empty (S12.4).
- **Effects:** an own edit's self copy before and after its POST answer (applied once, one history row); a refused edit and a refused reaction change no stored row; two devices editing at once end with the same text, history and count; unsend of a `sealed` own send; an original self copy after a local edit and after an unsend (S6.18); unsend at 24 hours and one millisecond past; a late answer for an edit or attachment of an unsent message restores nothing (S6.15, S12.4).
- **Trust generation:** a write to each trust table bumps `trust_state` in the same transaction (S6.19).

On a phone (device proofs): data protection classes (S3.2); the
section 9 budgets; restore from backup; `synchronous = FULL` cost per batch measured
with the `storage.write` signpost.
