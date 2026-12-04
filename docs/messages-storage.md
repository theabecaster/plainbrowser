# Messages: storage contract

Status: spec, revision 1, 2026-12-04, phase 0 (plan `docs/research/messages.md` §13 item 4).
What the app's `messages.sqlite` stores, how it is written and read, and what it needs from
Plain's own SQLite layer (`PlainSQLite`, `docs/research/grdb-removal.md` and
`docs/research/own-sqlite-design.md` on branch `own-sqlite`). Docs only; nothing is built.

## 1. Purpose

- One database file per signed-in iPhone holds every conversation, decrypted, plus the state
  that makes delivery exactly-once: the queue cursor, replay records, the outbox.
- It is written by one process (the app) through one writer connection, in batches, never on
  the main thread.
- It is built on `PlainSQLite`'s step-1 API (`DatabasePool`, `Database`, `Migrator`,
  `StoredRecord`), which step 2 keeps. Messages needs nothing GRDB-specific. Section 17 lists what
  it needs that the layer does not yet provide.
- Every rule below (S-numbers) is checked by a test or device proof listed in section 16.

## 2. Depends on

Assumptions the lead reconciles with the other phase 0 specs.

| # | Spec | Assumption |
|---|---|---|
| D1 | protocol | Client message ids are UUIDv7 (16 bytes). Account, device and conversation ids are opaque server strings. |
| D2 | protocol | An edit carries the message's full new content (text and card). A card that follows a send is an edit of kind `card`: it is not counted toward the 5 edits and shows no "Edited". |
| D3 | protocol | One reaction per person per message; a new one replaces the old; removing is an empty reaction. |
| D4 | protocol | Receipts are positions (`delivered_seq`, `read_seq` per member), not per-message rows. |
| D5 | protocol | The trust snapshot's byte format and fail-closed rules. This spec owns only where it lives, how it is written and its protection. |
| D6 | protocol, moderation | A report needs per-message evidence (signature, sealed bytes or a commitment). Storage keeps an opaque `evidence` blob per received message for 30 days. |
| D7 | wire | A send's answer carries the conversation `seq`. A refused send (stale membership, stale prekey, changed device list) records nothing on the server, so the same client id may be resealed. A client id reused with a different bundle hash gets a distinct refusal, `id_reused`. |
| D8 | wire | Each queue entry carries its queue number and the server's time. A page tells the client when the queue is drained. |
| D9 | wire | Read positions are sent to the server by their own request, not as envelopes. |
| D10 | notifications | Which messages count in the badge (`counted`), and the per-device `push_ref`. `GET /unread` returns `{badge, conversations: [{id, unread, pings, read_seq}]}`. |
| D11 | UX plan | Handoff records (Share extension), Save for Later (7 days), Sign Out wording. Strings this spec needs (section 13) are added to the UX string inventory, not invented here. |
| D12 | SQLite layer | The step-1 contract as committed on `own-sqlite` at `25449168`: `DatabasePool(path:label:prepare:)`, `read`, `write`, `writeWithoutTransaction`, `bootstrapWrite`, `observe(tracking:)`, `afterNextTransaction`, `releaseMemory`, `close`, `Migrator`, `DatabaseError.resultCode`. |

## 3. Files, locations and protection

| File | Location | Writer | Readers | Data protection | Device backup |
|---|---|---|---|---|---|
| `messages.sqlite`, `-wal`, `-shm` | `Library/Application Support/Messages/` | app | app | `completeUntilFirstUserAuthentication` | included |
| Stored attachments | `Library/Application Support/Messages/Attachments/<2 hex>/<name>` | app | app | same | included |
| Outgoing originals | `Library/Application Support/Messages/Outgoing/` | app | app | same | excluded |
| Thumbnails and decoded caches | `Library/Caches/Messages/` | app | app | same | excluded (system) |
| Trust snapshot | App Group `Messages/trust.snapshot` | app | both extensions | same | excluded |
| Handoff records | App Group `Messages/Handoff/<client id>/` | Share extension | app | same | excluded |
| Deletion marker | `Library/Application Support/Messages.deleting` | app | app | same | excluded |

Rules:

- **S3.1** The database, its WAL and SHM, and attachments MUST NOT be in the App Group. The
  extensions cannot open the app's container, so a second writer is impossible by construction.
- **S3.2** Every file above MUST carry `completeUntilFirstUserAuthentication` (checked on device
  with `FileAttributeKey.protectionKey` for all three database files after open, after a
  checkpoint and after relaunch). Why not `complete`: the app keeps working for seconds after the
  phone locks (an open stream, a background task finishing a batch); with `complete`, open SQLite
  files lose their key about 10 s after lock and a write in flight fails with an I/O error that
  can leave the connection unusable. The plan chose "protected until first unlock" (§8, Files);
  this keeps it.
- **S3.3** Excluded rows of the table MUST have `isExcludedFromBackup` set on their directory.
  The trust snapshot and handoff records are bound to this device's keys; restored onto another
  phone they would resend with a new device id (duplicates) or show stale trust.
- **S3.4** `Messages` is one per app, not per Plain profile. Plain Dev and Plain are different
  bundle ids and so have different containers and App Groups.
- **S3.5** In `-PlainTestMessages` runs, every path above comes from `TestIsolation.folder` (as
  `AppGroup.containerURL` does today); a test never opens the real files.
- **S3.6** Clear History and Data does not touch any file above (plan §9). Plain's iCloud sync
  never reads them.

## 4. Connections and the one writer

- **S4.1** `MessagesDatabase` lives in the `Storage` module, imports `Foundation` and
  `PlainSQLite` only, never UIKit or WebKit. The `Messages` engine target owns the single
  instance; no UI code holds it.
- **S4.2** It opens `messages.sqlite` with `DatabasePool(path:label: "Plain.Messages", prepare:)`:
  WAL, one writer, at most 2 readers (ask A2; until then the layer's 5, opened lazily, so 2 in
  practice).
- **S4.3** `prepare` runs on every connection: `PRAGMA secure_delete = ON`. After the pool is
  built, `bootstrapWrite` runs `PRAGMA synchronous = FULL` on the writer (ask A1: the pool's own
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
  `MessagesDatabase` opens a pool on this path, once per process (debug assert, ask A6). The
  extensions never link `MessagesDatabase`: `scripts/lib/check-isolation.zsh` fails the build if a
  file under `PlainShare/` or `PlainNotifications/` names it.
- **S4.6** The main thread never runs a statement on this file. Every call is `async` through
  the pool; the debug `.notOnQueue(.main)` assertion of the layer covers it.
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
  pending_account_key BLOB,
  device_list_version INTEGER NOT NULL DEFAULT 0,
  device_list BLOB,
  state INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);

CREATE TABLE contact_device (
  contact_id INTEGER NOT NULL REFERENCES contact(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  signing_key BLOB NOT NULL,
  list_version INTEGER NOT NULL,
  PRIMARY KEY (contact_id, device_id)
) WITHOUT ROWID;

CREATE TABLE peer_prekey (
  contact_id INTEGER NOT NULL,
  device_id TEXT NOT NULL,
  prekey_id INTEGER NOT NULL,
  public_key BLOB NOT NULL,
  signature BLOB NOT NULL,
  list_version INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  fetched_at INTEGER NOT NULL,
  PRIMARY KEY (contact_id, device_id),
  FOREIGN KEY (contact_id, device_id) REFERENCES contact_device(contact_id, device_id) ON DELETE CASCADE
) WITHOUT ROWID;

CREATE TABLE own_prekey (
  prekey_id INTEGER PRIMARY KEY,
  public_key BLOB NOT NULL,
  state INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  retired_at INTEGER,
  delete_by INTEGER
);

CREATE TABLE conversation (
  id INTEGER PRIMARY KEY,
  server_id TEXT NOT NULL UNIQUE,
  kind INTEGER NOT NULL,
  state INTEGER NOT NULL,
  title TEXT,
  avatar_attachment_id INTEGER,
  membership_version INTEGER NOT NULL DEFAULT 0,
  last_seq INTEGER NOT NULL DEFAULT 0,
  read_seq INTEGER NOT NULL DEFAULT 0,
  read_seq_sent INTEGER NOT NULL DEFAULT 0,
  cleared_seq INTEGER NOT NULL DEFAULT 0,
  unread_count INTEGER NOT NULL DEFAULT 0,
  unread_badge INTEGER NOT NULL DEFAULT 0,
  unread_pings INTEGER NOT NULL DEFAULT 0,
  server_unread INTEGER NOT NULL DEFAULT 0,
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
  previous_version INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  actor_id INTEGER NOT NULL REFERENCES contact(id),
  change BLOB NOT NULL,
  PRIMARY KEY (conversation_id, version)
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
  message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
  author_device TEXT NOT NULL,
  evidence BLOB NOT NULL,
  keep_until INTEGER NOT NULL
);
CREATE INDEX message_evidence_on_keep ON message_evidence(keep_until);

CREATE TABLE message_edit (
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  edit_index INTEGER NOT NULL,
  body TEXT,
  edited_at INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  PRIMARY KEY (message_id, edit_index)
) WITHOUT ROWID;

CREATE TABLE reaction (
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  reactor_id INTEGER NOT NULL REFERENCES contact(id),
  emoji TEXT NOT NULL,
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

CREATE TABLE attachment (
  id INTEGER PRIMARY KEY,
  message_id INTEGER REFERENCES message(id) ON DELETE CASCADE,
  server_id TEXT UNIQUE,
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
CREATE INDEX attachment_on_open ON attachment(state, expires_at) WHERE state IN (0, 1, 3, 10, 11, 12, 13);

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

CREATE TABLE queue_hold (
  queue_number INTEGER PRIMARY KEY,
  attachment_id INTEGER NOT NULL REFERENCES attachment(id) ON DELETE CASCADE,
  since INTEGER NOT NULL
);

CREATE TABLE block (
  account_id TEXT PRIMARY KEY NOT NULL,
  blocked_at INTEGER NOT NULL
) WITHOUT ROWID;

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
```

### Enumerations

| Column | Values |
|---|---|
| `contact.state` | 0 known (seen in a request or group), 1 accepted, 2 blocked |
| `own_prekey.state` | 0 current, 1 retired, 2 private key deleted |
| `conversation.kind` | 0 direct, 1 group |
| `conversation.state` | 0 active, 1 request, 2 left, 3 deleted (a tombstone: `cleared_seq` keeps old messages from returning) |
| `member.role` | 0 member, 1 admin |
| `message.kind` | 0 text, 1 media, 2 card, 3 system (membership and identity changes), 4 undecryptable (authentic sender, content unreadable) |
| `message.state` | 0 queued, 1 sent, 2 failed, 3 received, 4 unsent |
| `attachment.kind` | 0 photo, 1 video, 2 card image, 3 avatar |
| `attachment.direction` | 0 incoming, 1 outgoing |
| `attachment.state` | incoming: 0 remote, 1 downloading, 2 stored, 3 failed, 4 expired, 5 deleted; outgoing: 10 local, 11 uploading, 12 finalized, 13 sent, 14 cancelled |
| `outbox.kind` | 0 message, 1 edit, 2 unsend, 3 reaction, 4 receipt, 5 control (membership) |
| `outbox.state` | 0 waiting (attachments not finalized), 1 ready, 2 sealed, 3 failed, 4 expired |
| `outbox.source` | 0 app, 1 Share extension handoff |

### Column notes

- `message.sort_key`: the conversation `seq` once known; while unknown, `2^62 + message.id`, so a
  pending message sorts after every ordered one. When the `seq` arrives, both columns change in
  one statement. Bubbles are drawn in `sort_key` order only.
- `message.counted`: 1 when the message counts toward the badge under the notifications rules at
  arrival (D10). `conversation.unread_count` counts unread messages from others (bold row, own
  count); `unread_badge` counts those with `counted = 1`; `unread_pings` mentions and replies to
  you.
- `message.last_effect_seq`: the `seq` of the last edit applied; an edit with a lower or equal
  `seq` is ignored (D2).
- `message.reply_to_*`: the target's author and client id are always kept; `reply_to_id` is set
  when the target is present locally ("Original message not available" otherwise).
- `message_evidence`: one row per received message while it may be reported (D6), deleted at
  `keep_until` (30 days).
- `conversation.preview_message_id`: the list row's preview. Not a foreign key; it is recomputed in
  the same transaction as any change to the newest messages.
- `conversation.server_unread`: the `unread` of the last `GET /unread`, kept until the device's
  queue is next drained (D8). The list and caption show `max(unread_badge, server_unread)`.
- `account.device_key_hash`: SHA-256 of this device's Ed25519 public key. It binds the file to
  the device keys in the Keychain (section 11).
- `account.queue_committed`: the highest queue number whose effect is committed.
  `queue_acked`: the last acknowledgement the server confirmed.
- `queue_hold`: a queue entry committed except for a required attachment (S6.4).
- No CHECK constraints on product limits (body length, edit count, pins): limits live in
  `FixedChoices` (`MessagesRules`) and may change; SQLite cannot alter a CHECK without rebuilding
  the table. The engine enforces them before writing. The only CHECK is the single `account` row.

### Search index

`message_search` is an external-content FTS5 table over `message` (section 10). Its three
triggers keep it in step with the four text columns only, so `seq`, `state` and counter updates
never touch the index.

## 6. Writes

All writes go through `writer.write` (one `BEGIN IMMEDIATE` transaction each) in unstructured,
uncancelled engine tasks. The writer is serial, so a user action waits at most one batch.

### Receiving (the queue)

- **S6.1 Order.** Entries are processed in queue-number order. A batch is a **prefix** of the
  fetched page: if an entry needs the network before it can be decided (an unknown device list or
  account key), the batch ends before it, commits, and processing resumes from that entry after
  the fetch.
- **S6.2 Batch size.** At most 100 entries or 4 MB of decrypted content per write transaction,
  whichever comes first. Target: under 50 ms of writer time for 100 text messages on the Duo,
  `fsync` included (section 9).
- **S6.3 Work outside the transaction.** Decrypting, verifying, card parsing and downloading
  required attachments happen before `write` is called, never inside it. Inside the transaction
  the engine only inserts and updates.
- **S6.4 Required attachments.** Photos up to 2 MB and card images (plan §8) are downloaded,
  checked against their SHA-256, decrypted and written to their final path before the batch
  commits. If the download fails, the message commits with the attachment in state `failed` and
  a `queue_hold` row for its queue number. The engine retries; success deletes the hold. A hold
  older than 24 hours is deleted and the attachment stays `failed` (tap to retry until
  `expires_at`). Why: holding acknowledgements longer gains nothing (the server deletes the object
  at 30 days anyway) and makes the server redeliver everything after the hold on every reconnect.
- **S6.5 One outcome per entry.** In the transaction, each entry first runs
  `INSERT INTO replay (...) VALUES (...) ON CONFLICT DO NOTHING`. `changesCount == 0` means a
  replay: the entry has no other effect. Otherwise exactly one of:
  - **applied**: the message, edit, reaction, unsend, receipt or membership change is written;
  - **parked**: an edit, reaction or unsend whose target is not stored yet goes to
    `pending_effect`, and is applied in the transaction that inserts the target;
  - **undecryptable**: authentic but unreadable (for example its prekey is gone after a restore):
    a `message` row with kind 4 and no content;
  - **refused**: fails verification or policy (protocol): no row except the replay record, which
    stops a repeat. Counted in a diagnostics counter, never shown.
- **S6.6 Cursor.** The same transaction sets `account.queue_committed` to the batch's last queue
  number. A crash before `COMMIT` loses the batch and nothing was acknowledged.
- **S6.7 Acknowledgement after commit.** After `COMMIT` returns, the engine acknowledges up to
  `ack_floor = min(queue_hold.queue_number) - 1`, or `queue_committed` when there is no hold. It
  never acknowledges a number above `queue_committed`. On the server's answer it stores
  `queue_acked` (lazily, in the next write). A crash between commit and acknowledgement makes the
  server redeliver; S6.5 turns every redelivered entry into a replay.
- **S6.8 Counters in the same transaction.** Inserting, unsending or deleting a message and
  moving `read_seq` update `conversation.last_seq`, `unread_count`, `unread_badge`,
  `unread_pings`, `last_activity_at` and `preview_message_id` in the same transaction. Invariant
  (tested after every scenario step): each counter equals its `COUNT(*)` over `message` rows with
  `seq > read_seq`, from others, not unsent, not at or below `cleared_seq`.
- **S6.9 Change events.** The engine knows what each batch wrote. It registers one
  `afterNextTransaction` callback per write that yields a `MessagesChange` (conversation ids;
  message ids inserted, updated, removed) to an `AsyncStream`. Events arrive in commit order, and
  only for committed transactions. The UI diffs from these events and reads through readers; it
  never polls. Table observation (`observe(tracking:)`) is used only for the trust snapshot
  (S6.15).

### Sending (the outbox)

- **S6.10 Send is one transaction.** A send inserts the `message` row (state queued) and its
  `outbox` row (state `waiting` or `ready`) together, plus outgoing attachment rows. The bubble is
  drawn from the in-memory value before the write returns (`sendMs` is optimistic); the write is
  not on the `sendMs` path.
- **S6.11 Seal, commit, then send.** Before the first POST, the engine seals the bundle and
  stores `bundle`, `bundle_hash` and `membership_version` with state `sealed`, in a transaction
  that commits before the request starts. Every retry sends those exact bytes, so the server's
  same-hash rule returns the first answer (plan §8). The bundle is resealed only after a refusal
  that records nothing (D7); then `bundle` is cleared and the row returns to `ready`.
- **S6.12 Outcomes.**

  | Answer | Effect, in one transaction |
  |---|---|
  | accepted, with `seq` | `message.state` sent, `seq` and `sort_key` set; outbox row deleted; outgoing attachments `sent`, keys cleared |
  | `id_reused` (D7) | Treated as accepted without a `seq`: the Share extension already sent this id. The `seq` comes with the self copy |
  | stale membership, stale prekey, changed device list | back to `ready`, bundle cleared, resealed at once |
  | definitive refusal (blocked, not a member, too large) | outbox `failed`, `message.state` failed ("Not Delivered", Retry) |
  | client id older than 30 days | outbox `expired`, message failed. Retry makes a new client id for the same `message` row and a new outbox row |
  | network error, timeout, 5xx | stays `sealed`; `next_attempt_at` by backoff 0.5, 1, 2, 5, 15, 30 s (±20 %), then every 60 s while online. Never turns into `failed` on its own before 30 days; the UI shows "Waiting to send" |

- **S6.13 Order.** One outbox item per conversation is in flight at a time, oldest `id` first, so
  the server's `seq` order is the send order. Up to 4 conversations send in parallel.
- **S6.14 Receipts and read positions coalesce.** A newer `receipt` item for a conversation
  deletes older ones that are not yet `sealed`. The read position for the server (D9) is not in
  the outbox: `conversation.read_seq_sent` lags `read_seq`, and the engine sends while they
  differ.

### Trust snapshot (extension input)

- **S6.15** An `observe(tracking: ["account", "contact", "contact_device", "conversation",
  "member"], removeDuplicates: true)` builds the snapshot bytes (D5) on a reader after each
  commit that changed those tables; bursts coalesce. The engine writes them to
  `trust.snapshot.tmp` in the same directory, `fsync`s, sets the protection class, then renames
  over `trust.snapshot` (atomic). The file is never written in place. Its size is at most 1 MB
  (the Notification Service Extension's memory is small); past that, the oldest inactive
  conversations are left out, which the extension treats as unknown (fail closed).

### Handoff records (Share extension input)

- **S6.16 Writing (extension).** The extension writes a record by creating
  `Handoff/.tmp-<uuid>/`, writing `record.json` and its payload files there, `fsync`ing, then
  renaming the directory to `Handoff/<client id>/` (one atomic rename). It never changes a record
  after the rename. `record.json` holds: format version, client id, conversation server id (or
  none for Save for Later), the content, payload file names, created time.
- **S6.17 Import (app).** When signed in and the database is open, at launch and each foreground,
  the app imports every `Handoff/<client id>/` directory:
  1. If a `message` from this account with that client id exists (its self copy came first), skip
     to step 4.
  2. Move the payload files to `Outgoing/<client id>-<n>` (deterministic names, so a repeat after
     a crash finds them there).
  3. One transaction: insert the `message` (queued) and `outbox` row (`source` 1, state `ready`)
     with the record's client id; `INSERT ... ON CONFLICT(client_id) DO NOTHING`.
  4. After `COMMIT`, delete the directory.

  The app then seals and sends as for its own sends. If the extension's send had reached the
  server, the answer is `id_reused` (S6.12), so the message goes once. Why delete at import, not
  when the self copy arrives (plan §8): once the outbox holds the client id, the record's job is
  done, and a record that outlives its import would be imported again after a restore.
- **S6.18** `.tmp-*` directories older than 1 hour are deleted (an extension killed mid-write).
  Save for Later records (no conversation) are not imported; the composer offers them once, and
  they are deleted when used, discarded, or 7 days old (UX plan §4).

### Drafts

- **S6.19** A draft is written 1 s after the last keystroke, when the conversation is left, and
  when the app goes to the background; an empty draft deletes the row. Drafts are never written
  per keystroke.

## 7. Migrations

- **S7.1** `PlainSQLite`'s `Migrator`, identifiers `m1.initial`, `m2.<name>`, ... Each runs in one
  transaction with `PRAGMA foreign_key_check`, as the layer does. Its bookkeeping table keeps the
  layer's name (`grdb_migrations`); the name is historical and harmless.
- **S7.2** A shipped migration (any build that reached TestFlight) is never edited. Fixes are new
  migrations.
- **S7.3 Write floor.** `PRAGMA user_version` holds the lowest schema level a build must know to
  write this file. A migration that only adds (a table, a nullable column, an index) leaves it
  alone, so an older build keeps working. A migration that changes meaning (a new required
  column, a changed enum) raises it to its own level. A build whose known level is below
  `user_version` does not open the file: Messages shows its unavailable state, browsing is
  untouched, nothing is written. Test: a fixture with `user_version` one above the build's level
  opens nothing and changes no byte of the file.
- **S7.4** Every migration runs against the 100k-message fixture (section 16) in under 500 ms on
  the Duo, or it is written to run in batches after open.
- **S7.5** A migration that fails rolls back; Messages is unavailable for this launch and retries
  at the next. Browsing is never blocked.
- **S7.6** `m1.initial` also runs `INSERT INTO message_search(message_search, rank)
  VALUES('secure-delete', 1)` (FTS5 keeps it as a persistent setting).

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
| Unread caption | `SELECT total(max(unread_badge, server_unread)) FROM conversation WHERE state = 0` | `conversation_on_list` | 0.05 ms | 1 ms |
| Open conversation | `... FROM message WHERE conversation_id = ? ORDER BY sort_key DESC LIMIT 200` | `message_on_conversation_sort`, no temp b-tree | 0.3 ms | 3 ms |
| Older page | `... AND sort_key < ? ORDER BY sort_key DESC LIMIT 200` | same | 0.1 ms | 2 ms |
| Reactions, attachments of a page | `... WHERE message_id IN (<page ids>)` | primary key / `attachment_on_message` | 0.07 ms each | 1 ms each |
| Search | section 10 | FTS5 `MATCH`, then primary keys | 0.3 ms | 30 ms |
| Ingest duplicate check | `message_on_client` equality | unique index | 0.01 ms | 0.1 ms |
| Next mention | `... WHERE conversation_id = ? AND mentions_me = 1 AND sort_key > ? ORDER BY sort_key LIMIT 1` | `message_on_mentions` (covering) | 0.01 ms | 0.5 ms |
| Ingest batch, 100 text messages | inserts plus FTS triggers, one transaction | | 0.7 ms (no `fsync`) | 50 ms with `fsync` |

Rules:

- **S9.1** `conversationOpenMs` (150) and `messagesOpenMs` (150) are the gates; the database's
  share of each is under 10 ms on the Duo, measured by the `storage.read` signpost interval.
- **S9.2** A test runs `EXPLAIN QUERY PLAN` on every query in this table against the migrated
  fixture and fails on `SCAN message`, `SCAN conversation` (except the caption, which reads one
  index range), or `USE TEMP B-TREE FOR ORDER BY`.
- **S9.3** Pages: 200 messages a page (the plan's cell window); the list loads its first 100 rows,
  then the rest.
- **S9.4** Foreign keys that cascade or set NULL have an index on the child column
  (`message_on_reply_to`, `attachment_on_message`, `outbox_on_message`, `member_on_contact`, and
  primary keys), so deleting a message never scans a table. Contacts are never deleted while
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
attachments. Attachments dominate: their cost is in plan §8.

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
  WHERE message_search MATCH ? AND c.state = 0
  ORDER BY s.rowid DESC LIMIT 50
  ```

  Newest first (rowid is local insertion order). Requests (state 1) and blocked contacts are not
  searched. Inside one conversation, the same query adds `AND m.conversation_id = ?`.
- **S10.4 Deleted means gone from the file.** FTS5 `secure-delete` (S7.6) plus
  `secure_delete = ON` (S4.3) remove an unsent or deleted message's text from the database file.
  After a write that removed message text, the engine runs `checkpoint(.truncate)` within 5 s at
  idle, and at the next background; a `SQLITE_BUSY` answer (a reader holds an old snapshot) is
  retried at the next idle. Checked on a Mac with this schema: with both settings, an unsent
  message's unique word was found 0 times in the file after the checkpoint; with both off it was
  still there twice. Test: the same, in `swift test`, for unsend, conversation delete and edit
  (the old text of an edit stays only in `message_edit`, by design: "history on tap").
- **S10.5** Integrity: `INSERT INTO message_search(message_search, rank) VALUES('integrity-check',
  1)` passes after every scenario in the test suite.

## 11. Backup, restore, corruption and leaving

### Backup

The database and stored attachments are in device backups (plan §7). Keys are not: device keys
and the session token are this-device-only Keychain items.

### At every open: the device binding check

- **S11.1** After open, the engine reads the device signing key from the Keychain and compares
  SHA-256 of its public key with `account.device_key_hash`.
  - **Match:** normal. Own prekeys whose private key is missing from the Keychain (a restore onto
    the same iPhone from a backup older than a rotation) are set to state 2.
  - **Missing or different** (restored onto another iPhone, or the Keychain was reset): the file's
    history is kept and the device is **rebound**. The engine registers new device keys (protocol,
    auth), then in one transaction: sets the new `device_id`, `device_key_hash`,
    `queue_committed = 0`, `queue_acked = 0`; deletes `own_prekey` and `queue_hold`; for every
    outbox item not accepted, deletes it and marks its message failed ("Not Delivered", Retry
    with a new client id). Why not resend them: the server's duplicate key includes the sender
    device, so a resend from a new device would deliver twice whatever had already gone.
- **S11.2** The restored phone shows its full history and is a new device to friends (plan §14,
  Backup restore).
- **S11.3 Accepted limits.** A restore onto the same iPhone (keys restored with it) loses messages
  that arrived between the backup and the restore: the server deleted them on acknowledgement.
  Its older replay table means a server that kept those envelopes could deliver them again; they
  are genuine messages from their senders, shown once more.

### Corruption

- **S11.4** On `SQLITE_CORRUPT` or `SQLITE_NOTADB` from any operation (ask A9: codes must be
  exact), the engine closes the pool, deletes `Messages/` (database and attachments; corrupt files
  hold plaintext and are not kept), creates an empty database and rebinds as in S11.1. New device
  keys make every envelope sealed to the old ones unreadable, so losing the replay table cannot
  let anything be replayed. The UI says history on this iPhone could not be read (string: D11).
  `PRAGMA quick_check` is not run at open (cost); only on demand from the debug menu.

### Disk full

- **S11.5** `SQLITE_FULL`, or a failed attachment write, rolls the batch back; nothing is
  acknowledged; receiving pauses until the next foreground or 60 s, sends stay queued. The UI
  names the cause (string: D11).

### Sign Out and Delete Account

- **S11.6** In this order, each step finishing before the next:
  1. Write the empty marker `Messages.deleting` (and `fsync` its directory).
  2. Stop the engine; `close` the pool and wait until every connection is closed (ask A5).
  3. Delete `Library/Application Support/Messages/`, `Library/Caches/Messages/` and the App
     Group's `Messages/` (snapshot and handoff records).
  4. Keychain items and server calls (protocol, auth).
  5. Delete the marker.

  At launch, before anything else touches Messages, a present marker means steps 2 to 5 run again
  (off the main thread). Test: the process killed after each step leaves no message file once the
  next launch finishes.

## 12. Attachments

### States

| From | Event | To |
|---|---|---|
| (incoming row) | message committed | remote (0) |
| remote, failed | download starts | downloading (1) |
| downloading | SHA-256 checks, decrypted, file written and renamed into place | stored (2); `key` set to NULL |
| downloading | error | failed (3); `attempts + 1` |
| remote, failed | `now >= expires_at` | expired (4); `key` NULL ("No longer available") |
| any incoming | message unsent or deleted | deleted (5); file removed |
| (outgoing row) | picked | local (10) |
| local | reserve and PUT start | uploading (11) |
| uploading | `finalize` succeeds | finalized (12) |
| finalized | message accepted | sent (13); `key` NULL |
| local, uploading | user cancels or message deleted | cancelled (14); staged file removed |

- **S12.1** `expires_at` = the queue entry's server time (D8) + 30 days − 1 hour. The hour is a
  margin against the server's deletion job running early.
- **S12.2** Downloaded files are stored decrypted (the database is too) under
  `Attachments/<first 2 hex of name>/<name>`, where `name` is 32 random hex characters. A file is
  written as `<name>.tmp` and renamed after its hash checks, then its row commits. A file without a
  row is an orphan (S13.1); a `stored` row without a file becomes `failed`.
- **S12.3** Larger photos and videos download on arrival over Wi-Fi, otherwise on tap (plan §8).
  At most 3 downloads at once.

## 13. Maintenance

Daily, at idle while the app is in the foreground, or in a `BGProcessingTask`. Each step deletes in
chunks of 500 rows per write transaction, so no write blocks the writer for long.

| Step | Rule |
|---|---|
| S13.1 Files | Orphan attachment files deleted; `.tmp` files older than 1 hour deleted; `Outgoing/` files with no outbox or `local`/`uploading` row deleted |
| S13.2 Replay records | `DELETE FROM replay WHERE sent_at < now − 37 days − 10 minutes`. Safe because the protocol refuses timestamps more than 37 days behind, so a deleted record can never be needed |
| S13.3 Parked effects | `pending_effect` with `sent_at` older than 37 days deleted (its target can no longer arrive) |
| S13.4 Evidence | `message_evidence` past `keep_until` deleted |
| S13.5 Attachments | `remote` and `failed` past `expires_at` become `expired` |
| S13.6 Outbox | items whose client id is older than 30 days become `expired` (S6.12) |
| S13.7 Holds | `queue_hold` older than 24 hours deleted (S6.4) |
| S13.8 Own prekeys | rows past `delete_by`, or whose private key the protocol deleted, removed |
| S13.9 Handoff | as S6.18 |
| S13.10 SQLite | `PRAGMA optimize`; FTS5 `optimize` once a week; `VACUUM` only when free pages exceed 25 % and 8 MB, in a `BGProcessingTask` with the phone charging (it needs twice the space and holds the writer) |

## 14. Failure handling

| Failure | What happens | Lost |
|---|---|---|
| Crash before a batch's `COMMIT` | Rolled back; nothing acknowledged; redelivered | nothing |
| Crash between `COMMIT` and acknowledgement | Redelivered; every entry is a replay (S6.5) | nothing |
| OS crash right after acknowledgement | `synchronous = FULL` kept the commit | nothing |
| Sudden power loss within seconds of an acknowledgement | Accepted limit: Apple's `fsync` does not flush the drive cache (`F_FULLFSYNC` is not used, for its cost per commit) | that batch, rarely |
| Crash after sealing, before or during the POST | The same bundle bytes are resent (S6.11) | nothing |
| Crash between the import transaction and deleting a handoff directory | The next import finds the client id and only deletes it (S6.17) | nothing |
| Extension killed mid-write of a handoff record | `.tmp-*` directory, never imported, swept after 1 hour; the user saw no "Sent" | that share (the extension never reported it sent) |
| Edit, reaction or unsend before its target | Parked, applied with the target (S6.5) | nothing |
| Required attachment download fails | Hold, retried, released after 24 hours (S6.4) | nothing until the server's 30 days |
| Migration fails | Rolled back; Messages unavailable this launch (S7.5) | nothing |
| Newer schema than the build (TestFlight rollback) | Not opened (S7.3) | nothing |
| Corrupt database | Wiped and rebound (S11.4) | history on this iPhone |
| Disk full | Rolled back, paused (S11.5) | nothing |
| Restored onto another iPhone | Rebound (S11.1); unaccepted sends marked failed | nothing shown as sent |
| Memory warning | `releaseMemory()` (S4.7) | nothing |
| Reader holds an old snapshot during a TRUNCATE checkpoint | `SQLITE_BUSY`; retried at the next idle (S10.4) | nothing |

## 15. Limits

| Limit | Value | Where |
|---|---|---|
| Writers | 1 process, 1 connection | S4.5 |
| Readers | 2 | S4.2, ask A2 |
| Batch | 100 entries or 4 MB decrypted | S6.2 |
| Writer time per batch, Duo | under 50 ms for 100 text messages | S6.2 |
| Page | 200 messages | S9.3 |
| List first load | 100 conversations | S9.3 |
| Search results | 50 | S10.3 |
| Hold on a queue entry | 24 hours | S6.4 |
| Replay records | 37 days by sender time, plus 10 minutes | S13.2 |
| Evidence | 30 days | S13.4 |
| Outbox life | 30 days from the client id's time | S6.12 |
| Concurrent sends | 1 per conversation, 4 conversations | S6.13 |
| Concurrent downloads | 3 | S12.3 |
| Trust snapshot | 1 MB | S6.15 |
| Handoff `.tmp` age | 1 hour | S6.18 |
| Save for Later | 7 days | S6.18 |
| Draft write delay | 1 s | S6.19 |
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
  the counter invariant (S6.8), the one-outcome rule (S6.5) and the acknowledgement floor (S6.7).
  Killed (by a thrown error injected) before `COMMIT`, after `COMMIT` before acknowledgement: no
  duplicate rows, no lost rows.
- **Outbox:** each row of S6.12; retries send byte-identical bundles; ordering per conversation.
- **Handoff:** import with a crash injected after each step of S6.17; a self copy that arrives
  before the import; `.tmp-*` sweep.
- **Secure delete:** S10.4.
- **Write floor:** S7.3.
- **Binding:** S11.1 for match, missing and different keys; S11.6 killed after each step.
- **Maintenance:** each row of section 13 at its boundary (one millisecond before and after).
- **Change events:** commit order, none for a rolled-back write (S6.9).

On the Duo (device proofs, with the plan's §14 list): data protection classes (S3.2); the
section 9 budgets; restore from backup (plan §14); `synchronous = FULL` cost per batch measured
with the `storage.write` signpost.

## 17. Asks for the SQLite layer

What `messages.sqlite` needs from `PlainSQLite` that it does not yet provide, or relies on
without a contract test. For the GRDB-replacement work to decide; Messages has a step-1
workaround for each, so none blocks phase 1.

| # | Ask | Why | Step-1 workaround |
|---|---|---|---|
| A1 | Writer pragmas that survive the pool's setup: an option for `synchronous` (or a writer-only setup closure run after the pool's own `journal_mode`/`synchronous` statements), and a contract guarantee that the writer connection is never reopened during the pool's life | The pool sets `synchronous = NORMAL` after `prepare` (design §2, setup step 8); Messages needs `FULL` (S4.3) | `PRAGMA synchronous = FULL` in `bootstrapWrite` right after init, read back by a test |
| A2 | A reader count per pool (`DatabasePool(..., maximumReaderCount:)`) | `databaseReaderCount = 5` is fixed; Messages needs 2, and each reader costs a page cache | none needed: readers open lazily and Messages rarely runs 3 reads at once |
| A3 | Open flags per pool, at least `SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION` (Apple's SQLite, in the iOS 27.2 SDK's `sqlite3.h`), applied by SQLite to the `-wal` and `-shm` it creates | S3.2 wants the class explicit on all three files, not inherited by default | Storage sets the class on the three files after open and checks it on device; it is already the system default for app files |
| A4 | Two `DatabasePool`s in one process on different files, each with its own label, queues, caches and observation registry, and no process-global state between them; a contract test runs `AppDatabase` and a second pool interleaved | Messages is a second pool beside `AppDatabase` | Profiles already open several pools; Messages adds a test on its side |
| A5 | `close()` that returns only after every connection is closed (an `async` form that waits for readers in use), and throws on later use | Sign Out deletes the files right after closing (S11.6); today a reader in use closes when it is released | Stop the engine and await its in-flight reads before `close()` |
| A6 | A debug assertion that one process never opens two pools on the same path | S4.5 | A path registry in `MessagesDatabase` |
| A7 | Keep `afterNextTransaction` callbacks in commit order, exactly once, before the writer takes its next operation, and never for a rolled-back transaction, in both backends (design §4 says so; listed so the contract test stays) | Change events (S6.9) | none needed while the design holds |
| A8 | `checkpoint(.truncate)` throws a distinguishable `SQLITE_BUSY` when it cannot finish | S10.4 retries on BUSY | GRDB's behavior, as the plan keeps it |
| A9 | Exact `DatabaseError.resultCode` and `extendedResultCode` for `SQLITE_FULL`, `SQLITE_CORRUPT`, `SQLITE_NOTADB` and `SQLITE_BUSY`, with a contract test per code. The removal plan says no production code inspects codes; Messages will | S11.4, S11.5, S10.4 | The step-1 backend maps GRDB's codes; Messages tests them itself |

## 18. Open questions for the owner

None. Product choices this spec made are inside the plan's decisions; accepted limits are written
where they apply (S10.1 search in scripts without spaces, S11.3 same-device restore, section 14
power loss).

## 19. Review history

- 2026-12-04, revision 1 written. Codex rounds below.
