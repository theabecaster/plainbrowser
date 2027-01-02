import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite

/// `messages.sqlite` (docs/messages-storage.md): the one writer of Messages' data. The engine owns
/// the single instance; no UI code holds it. Every entry point runs on the SQLite layer's own
/// queues, never the main thread.
final class MessagesStore: Sendable {
    let writer: any DatabaseWriter
    /// The folder that holds the database and the attachments; nil in memory.
    let directory: URL?

    static var migrator: Migrator {
        var m = Migrator()
        m.registerMigration("m1.initial") { db in try db.execute(sql: MessagesSchema.initial) }
        // The engine's own columns and tables, beside the spec's (docs/decisions.md, "Messages
        // engine: storage choices").
        m.registerMigration("m2.engine") { db in
            try db.execute(sql: """
                CREATE TABLE engine_value (
                  key TEXT PRIMARY KEY NOT NULL,
                  value BLOB NOT NULL
                ) WITHOUT ROWID;
                ALTER TABLE contact ADD COLUMN verified_at INTEGER;
                ALTER TABLE contact ADD COLUMN verified_method INTEGER;
                ALTER TABLE conversation ADD COLUMN peer_contact_id INTEGER;
                ALTER TABLE conversation ADD COLUMN outgoing_request INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN profile_sent INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE message ADD COLUMN delivered INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE message ADD COLUMN read INTEGER NOT NULL DEFAULT 0;
                """)
        }
        m.registerMigration("m3.groups") { db in
            // The person a group request is from.
            try db.execute(sql: "ALTER TABLE conversation ADD COLUMN added_by_contact_id INTEGER")
        }
        m.registerMigration("m4.pending_prekeys") { db in
            // A prekey signed and stored before its upload (state 3) keeps the bytes it was sent
            // with, so a lost answer retries the very same keys.
            try db.execute(sql: """
                ALTER TABLE own_prekey ADD COLUMN signed_pk BLOB;
                ALTER TABLE own_prekey ADD COLUMN signed_sig BLOB;
                """)
        }
        m.registerMigration("m4.trust") { db in
            // The whole pin (docs/decisions.md "Messages trust: the stored pin"); commit rows that
            // wait for their actor's key; the accounts a sent message left out ("Not delivered to
            // Ana").
            try db.execute(sql: """
                ALTER TABLE contact ADD COLUMN trust_record BLOB;
                CREATE TABLE held_commit (
                  id INTEGER PRIMARY KEY,
                  queue_number INTEGER NOT NULL,
                  seq INTEGER NOT NULL,
                  conversation_server_id TEXT NOT NULL,
                  actor_account TEXT NOT NULL,
                  change BLOB NOT NULL,
                  received_at INTEGER NOT NULL
                );
                CREATE INDEX held_commit_on_conversation ON held_commit(conversation_server_id, queue_number);
                CREATE TABLE message_exclusion (
                  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                  contact_id INTEGER NOT NULL REFERENCES contact(id) ON DELETE CASCADE,
                  content BLOB,
                  copy_client_id BLOB,
                  copy_seq INTEGER,
                  delivered INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (message_id, contact_id)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("m4.account-data") { db in
            // docs/messages-account-data.md: the history log's records waiting to go up, the ids
            // this device has written or read, records whose conversation is not here yet, ids to
            // forget on the server, and the messages stored before the log existed (each becomes
            // one snapshot record).
            try db.execute(sql: """
                CREATE TABLE history_out (
                  record_id BLOB PRIMARY KEY NOT NULL,
                  record BLOB NOT NULL,
                  created_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE history_seen (
                  record_id BLOB PRIMARY KEY NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE history_inbox (
                  record_id BLOB PRIMARY KEY NOT NULL,
                  conversation_server_id TEXT NOT NULL,
                  seq INTEGER NOT NULL,
                  record BLOB NOT NULL,
                  received_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE INDEX history_inbox_on_conversation ON history_inbox(conversation_server_id, seq);
                CREATE TABLE history_forget (
                  record_id BLOB PRIMARY KEY NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE history_seed (
                  message_id INTEGER PRIMARY KEY NOT NULL
                );
                CREATE TABLE history_ref (
                  target BLOB NOT NULL,
                  record_id BLOB NOT NULL,
                  PRIMARY KEY (target, record_id)
                ) WITHOUT ROWID;
                INSERT INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL AND state != 4 AND kind IN (0, 2, 5);
                ALTER TABLE message ADD COLUMN author_device TEXT;
                ALTER TABLE message ADD COLUMN snapshot_seq INTEGER NOT NULL DEFAULT 0;
                """)
        }
        m.registerMigration("m5.key-notice") { db in
            // "Ana's identity changed." in each conversation shared with her, at the place it
            // happened (docs/decisions.md "Messages: the Accept row"). This device's own line:
            // never sent, never in the history log. `accepted_at` settles it, on whichever of the
            // account's devices the choice was made.
            try db.execute(sql: """
                CREATE TABLE key_notice (
                  id INTEGER PRIMARY KEY,
                  conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                  contact_id INTEGER NOT NULL REFERENCES contact(id) ON DELETE CASCADE,
                  sort_key INTEGER NOT NULL,
                  at INTEGER NOT NULL,
                  devices INTEGER NOT NULL DEFAULT 0,
                  accepted_at INTEGER
                );
                CREATE INDEX key_notice_on_conversation ON key_notice(conversation_id, sort_key);
                CREATE INDEX key_notice_on_contact ON key_notice(contact_id) WHERE accepted_at IS NULL;
                """)
        }
        m.registerMigration("m6.history-wait") { db in
            // History records whose sender device this phone has not learned yet, or whose sender's
            // new key waits for Accept: tried again when that sender's pin moves (`ready`). A
            // parked effect keeps when it was parked, so one whose target never comes expires
            // (storage S13.3).
            try db.execute(sql: """
                CREATE TABLE history_wait (
                  record_id BLOB PRIMARY KEY NOT NULL,
                  sender_account TEXT NOT NULL,
                  record BLOB NOT NULL,
                  ready INTEGER NOT NULL DEFAULT 0,
                  parked_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE INDEX history_wait_on_sender ON history_wait(sender_account, ready);
                ALTER TABLE pending_effect ADD COLUMN parked_at INTEGER NOT NULL DEFAULT 0;
                """)
        }
        m.registerMigration("m5.key-notice-quiet") { db in
            // `quiet` (docs/decisions.md "Messages: key changes"): an unverified friend's new key
            // is taken by itself, and its row is the notice with Check Code, never the Accept card.
            try db.execute(sql: "ALTER TABLE key_notice ADD COLUMN quiet INTEGER NOT NULL DEFAULT 0")
        }
        m.registerMigration("m7.name-versions") { db in
            // Names keep the newest one, not the one applied last: a friend's by its server time
            // (`name_at`; it comes in many conversations), a group's by its `seq` (`title_seq`).
            try db.execute(sql: """
                ALTER TABLE contact ADD COLUMN name_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN title_seq INTEGER NOT NULL DEFAULT 0;
                """)
        }
        m.registerMigration("m8.profile-photos") { db in
            // Profile photos (protocol §9 `profile`, docs/decisions.md "Messages: profile photos").
            // `profile_sent` 2: the name went and the photo is still owed. `photo_at`: the newest
            // profile's server time that spoke about the photo. `avatar_attachment_id`: the photo
            // shown, an attachment row of kind 3.
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN profile_photo_ref BLOB;
                ALTER TABLE conversation ADD COLUMN profile_photo_hash BLOB;
                ALTER TABLE conversation ADD COLUMN profile_photo_expires INTEGER;
                ALTER TABLE contact ADD COLUMN photo_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE contact ADD COLUMN photo_pending_id INTEGER;
                """)
        }
        m.registerMigration("m9.media-send") { db in
            // Storage §12: a file's name, the inline stand-in, whether an outgoing file is still
            // the picked one (not yet compressed), when a transfer tries next, and whether an
            // incoming one loads by itself.
            try db.execute(sql: """
                ALTER TABLE attachment ADD COLUMN title TEXT;
                ALTER TABLE attachment ADD COLUMN thumb BLOB;
                ALTER TABLE attachment ADD COLUMN prepared INTEGER NOT NULL DEFAULT 1;
                ALTER TABLE attachment ADD COLUMN next_attempt_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE attachment ADD COLUMN auto INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE file_removal (name TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID;
                CREATE TRIGGER attachment_file_ad AFTER DELETE ON attachment WHEN old.file_name IS NOT NULL BEGIN
                  INSERT OR IGNORE INTO file_removal (name) VALUES (old.file_name);
                END;
                CREATE TRIGGER attachment_file_au AFTER UPDATE OF file_name ON attachment
                  WHEN old.file_name IS NOT NULL AND (new.file_name IS NULL OR new.file_name != old.file_name) BEGIN
                  INSERT OR IGNORE INTO file_removal (name) VALUES (old.file_name);
                END;
                """)
            // S12.5: a file whose row went is removed after the commit by `sweepAttachmentFiles`,
            // whatever its age, and again after a crash.
        }
        m.registerMigration("m10.deleted-for-me") { db in
            // Messages deleted for me on any phone of the account (protocol §9C kind 4): `target`
            // is conversation || author || client id. The queue, the history log and a placeholder
            // never bring one back. A deleted conversation takes the names its range covers.
            try db.execute(sql: """
                CREATE TABLE message_deleted (
                  target BLOB PRIMARY KEY NOT NULL,
                  seq INTEGER NOT NULL DEFAULT 0,
                  at INTEGER NOT NULL
                ) WITHOUT ROWID;
                """)
            // A phone that read the log before this migration marked deletion records seen as an
            // unknown kind: it reads the log once more for them (`rescanDeletions`).
            try db.execute(sql: """
                INSERT OR IGNORE INTO engine_value (key, value)
                SELECT 'history.rescan-deletions', x'01' WHERE EXISTS (SELECT 1 FROM engine_value WHERE key = 'history.cursor')
                """)
        }
        m.registerMigration("m11.accept-proof") { db in
            // Protocol §10A. `accept_proven`: this device checked the other member's signed accept
            // statement for this DM; other proof is read when needed
            // (`MessagesEngine.unprovenSQL`), so whether a DM waits is never stored. `accept_owed`:
            // the mark of an accept made on this device whose statement the server does not hold
            // yet. `accepted_contact_id`: whom an Accept tapped on this device accepted (a DM's
            // other member, or who had added them to the group); 0 for none. `accept_refused`: the
            // person deleted, declined or left it on this device, never cleared: a group that has
            // it is no evidence for signing with no tap, and a DM that has it is never signed so.
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN accept_proven INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN accept_owed INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN accepted_contact_id INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN accept_refused INTEGER NOT NULL DEFAULT 0;
                UPDATE conversation SET accept_refused = 1 WHERE state = 3;
                """)
        }
        m.registerMigration("m12.hidden") { db in
            // docs/decisions.md, "Hidden messages". Marks use the names the settings record uses
            // (the chat's server id and the message's client id), so one can arrive before its
            // message does. `local_only`: past the record's mark limit, kept on this phone only.
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN hides_media INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE hidden_mark (
                  conversation TEXT NOT NULL,
                  message TEXT NOT NULL,
                  local_only INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (conversation, message)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("m13.group-photo") { db in
            // Protocol §9 `group_meta`, docs/decisions.md "Messages: group photos".
            // `avatar_attachment_id`: the photo shown; `photo_pending_id`: the one on its way. The
            // newest word wins by `photo_seq` (the `seq` of the change, which a repeat names in
            // `of`). `photo_hash`: NULL for no photo. `photo_by`: NULL when only a repeat said so.
            // `photo_repeat` 1: this device owes the group the photo again (it added someone).
            // `photo_fresh_until`: until when the server holds a copy, as far as this device heard.
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN photo_pending_id INTEGER;
                ALTER TABLE conversation ADD COLUMN photo_seq INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN photo_hash BLOB;
                ALTER TABLE conversation ADD COLUMN photo_by INTEGER;
                ALTER TABLE conversation ADD COLUMN photo_repeat INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN photo_fresh_until INTEGER NOT NULL DEFAULT 0;
                """)
        }
        // Ranges bound to the text they count (`StoredMentions`): a path that changes `body`
        // without them leaves ranges readers ignore.
        m.registerMigration("m14.mentions") { db in
            try db.execute(sql: "ALTER TABLE message ADD COLUMN mentions TEXT; ALTER TABLE draft ADD COLUMN mentions TEXT")
        }
        m.registerMigration("m15.list-time") { db in
            // Every conversation with messages takes its latest one's time again
            // (`MessagesEngine.listTime`): chats restored from the history log held the time of the
            // restore. `repairThreadOrder` first: the list's time reads that order.
            try MessagesEngine.repairThreadOrder(in: db)
            try MessagesEngine.repairListTimes(in: db)
        }
        // `comment_mention`: one row per friend a comment's post told, until its card is in the
        // outbox (`post_unknown` 1 once a post may have left: marked before it is sent, cleared
        // only by a definite refusal). `comment_retraction`: a Delete within 2 minutes, owned by
        // the engine until the server's answer is definite (`phase`: 0 deleting, 1 confirmed;
        // `unknown` 1 after a request with no answer; `needs_mine` 1: `GET …/mine` settles it;
        // `unsends_done` 1 once the cards were taken back). `comment_mention_removed`: the comments
        // this account removed its name from, by a card. Ids are lowercase UUID text, as the
        // comments API spells them.
        m.registerMigration("m16.comment-mentions") { db in
            try db.execute(sql: """
                CREATE TABLE comment_mention (
                  comment_id TEXT NOT NULL,
                  host TEXT NOT NULL,
                  page TEXT,
                  created_at INTEGER NOT NULL,
                  last_attempt_at INTEGER NOT NULL,
                  recipient_account TEXT NOT NULL,
                  client_id BLOB NOT NULL,
                  state INTEGER NOT NULL,
                  post_unknown INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (comment_id, recipient_account)
                ) WITHOUT ROWID;
                CREATE INDEX comment_mention_on_recipient ON comment_mention(recipient_account, created_at);
                CREATE TABLE comment_retraction (
                  comment_id TEXT PRIMARY KEY NOT NULL,
                  host TEXT NOT NULL,
                  tapped_at INTEGER NOT NULL,
                  phase INTEGER NOT NULL DEFAULT 0,
                  unknown INTEGER NOT NULL DEFAULT 0,
                  needs_mine INTEGER NOT NULL DEFAULT 0,
                  last_sent_at INTEGER,
                  unsends_done INTEGER NOT NULL DEFAULT 0
                ) WITHOUT ROWID;
                CREATE TABLE comment_mention_removed (
                  comment_id TEXT PRIMARY KEY NOT NULL,
                  removed_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                """)
        }
        // A `comment_mention` row is the reservation, keyed by comment and recipient. Its card's
        // `client_id` (a UUIDv7 the server refuses after 30 days, the NSE after 7) is minted only
        // when the card first enters the outbox, so it is NULL until then.
        m.registerMigration("m17.comment-mention-client-at-enqueue") { db in
            try db.execute(sql: """
                CREATE TABLE comment_mention_new (
                  comment_id TEXT NOT NULL,
                  host TEXT NOT NULL,
                  page TEXT,
                  created_at INTEGER NOT NULL,
                  last_attempt_at INTEGER NOT NULL,
                  recipient_account TEXT NOT NULL,
                  client_id BLOB,
                  state INTEGER NOT NULL,
                  post_unknown INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (comment_id, recipient_account)
                ) WITHOUT ROWID;
                INSERT INTO comment_mention_new
                  (comment_id, host, page, created_at, last_attempt_at, recipient_account, client_id, state, post_unknown)
                  SELECT comment_id, host, page, created_at, last_attempt_at, recipient_account,
                    CASE WHEN state IN (2, 4) THEN client_id END, state, post_unknown
                  FROM comment_mention;
                DROP TABLE comment_mention;
                ALTER TABLE comment_mention_new RENAME TO comment_mention;
                CREATE INDEX comment_mention_on_recipient ON comment_mention(recipient_account, created_at);
                """)
        }
        m.registerMigration("perf_message_indexes") { db in
            try db.execute(sql: MessagesSchema.perfMessageIndexes)
        }
        m.registerMigration("m18.countdowns") { db in
            // `countdown`: the member a message carried (`void` 1: stored while the chat was a
            // request, never a countdown). `countdown_event`: every change and reaction on a
            // countdown, keyed by its sender and client id, with its own `seq` and `at`, so the
            // fold runs in `seq` order whatever order they came in (a change may land before its
            // countdown). `countdown_local`: this phone's own reminder and Live Activity, never
            // shared. `reaction.answer`: the answer a reaction of this account carries while it is
            // on its way.
            try db.execute(sql: """
                CREATE TABLE countdown (
                  message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
                  conversation_id INTEGER NOT NULL,
                  sender_account TEXT NOT NULL,
                  client_id BLOB NOT NULL,
                  duration_s INTEGER NOT NULL,
                  line INTEGER,
                  void INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX countdown_on_sender ON countdown(conversation_id, sender_account);
                CREATE TABLE countdown_event (
                  account TEXT NOT NULL,
                  client_id BLOB NOT NULL,
                  conversation_id INTEGER NOT NULL,
                  target_sender TEXT NOT NULL,
                  target_client BLOB NOT NULL,
                  kind INTEGER NOT NULL,
                  answer TEXT,
                  seq INTEGER,
                  at INTEGER,
                  PRIMARY KEY (account, client_id)
                ) WITHOUT ROWID;
                CREATE INDEX countdown_event_on_target ON countdown_event(conversation_id, target_sender, target_client);
                CREATE TABLE countdown_local (
                  key TEXT PRIMARY KEY,
                  scheduled_for INTEGER,
                  fired INTEGER NOT NULL DEFAULT 0,
                  activity_id TEXT,
                  activity_boot INTEGER,
                  dismissed INTEGER NOT NULL DEFAULT 0,
                  suppressed INTEGER NOT NULL DEFAULT 0
                ) WITHOUT ROWID;
                ALTER TABLE reaction ADD COLUMN answer TEXT;
                ALTER TABLE held_envelope ADD COLUMN server_at INTEGER;
                -- A leave or a block suppresses every countdown of that chat or sender on this
                -- phone, in the same transaction (§14.8 R4, R13 of the code review): only a tap
                -- here clears it, never an unblock or a rejoin.
                CREATE TABLE countdown_suppressed (message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE);
                CREATE TRIGGER countdown_suppress_left AFTER UPDATE OF state ON conversation
                  WHEN NEW.state = 2 AND OLD.state != 2 BEGIN
                  INSERT OR IGNORE INTO countdown_suppressed (message_id) SELECT message_id FROM countdown WHERE conversation_id = NEW.id;
                END;
                CREATE TRIGGER countdown_suppress_blocked AFTER INSERT ON block BEGIN
                  INSERT OR IGNORE INTO countdown_suppressed (message_id) SELECT message_id FROM countdown WHERE sender_account = NEW.account_id;
                END;
                """)
        }
        m.registerMigration("m19.countdown-effects") { db in
            // The countdown effects runner's state: `countdown_local` per account,
            // `countdown_card_local` per card, and `countdown_known`, so conversation-left checks
            // stay true even after `clearConversation` deletes the message and countdown rows on
            // Leave Group.
            try db.execute(sql: """
                CREATE TABLE countdown_local_new (
                  account_tag TEXT NOT NULL DEFAULT '',
                  key TEXT NOT NULL,
                  scheduled_for INTEGER,
                  fired INTEGER NOT NULL DEFAULT 0,
                  activity_id TEXT,
                  activity_boot INTEGER,
                  dismissed INTEGER NOT NULL DEFAULT 0,
                  suppressed INTEGER NOT NULL DEFAULT 0,
                  rem_state INTEGER NOT NULL DEFAULT 0,
                  rem_fire_ms INTEGER,
                  rem_arming_fire_ms INTEGER,
                  rem_redacted INTEGER NOT NULL DEFAULT 0,
                  rem_decided_consumed INTEGER NOT NULL DEFAULT 0,
                  verification_end_ms INTEGER,
                  stop_mark INTEGER NOT NULL DEFAULT 0,
                  stop_remove_open INTEGER NOT NULL DEFAULT 0,
                  seen_boot INTEGER,
                  gone_boot INTEGER,
                  delivered_end_ms INTEGER,
                  chat_opened INTEGER NOT NULL DEFAULT 0,
                  row_answered_nothing INTEGER NOT NULL DEFAULT 0,
                  start_intent TEXT,
                  PRIMARY KEY (account_tag, key)
                ) WITHOUT ROWID;
                INSERT INTO countdown_local_new (
                  account_tag, key, scheduled_for, fired, activity_id, activity_boot, dismissed, suppressed
                )
                SELECT '', key, scheduled_for, fired, activity_id, activity_boot, dismissed, suppressed
                FROM countdown_local;
                DROP TABLE countdown_local;
                ALTER TABLE countdown_local_new RENAME TO countdown_local;
                UPDATE countdown_local SET rem_state = 4 WHERE fired = 1;
                UPDATE countdown_local SET rem_state = 2, rem_fire_ms = scheduled_for WHERE fired = 0 AND scheduled_for IS NOT NULL;
                CREATE TABLE countdown_card_local (
                  account_tag TEXT NOT NULL DEFAULT '',
                  key TEXT NOT NULL,
                  activity_id TEXT NOT NULL,
                  is_local INTEGER NOT NULL DEFAULT 0,
                  seen INTEGER NOT NULL DEFAULT 0,
                  verified INTEGER NOT NULL DEFAULT 0,
                  ending INTEGER NOT NULL DEFAULT 0,
                  stop_end_open INTEGER NOT NULL DEFAULT 0,
                  seen_drain INTEGER,
                  PRIMARY KEY (account_tag, key, activity_id)
                ) WITHOUT ROWID;
                CREATE TABLE countdown_known (
                  conversation_id INTEGER NOT NULL,
                  sender_account TEXT NOT NULL,
                  client_id BLOB NOT NULL,
                  created_at INTEGER,
                  PRIMARY KEY (conversation_id, sender_account, client_id)
                ) WITHOUT ROWID;
                CREATE INDEX countdown_known_on_conversation ON countdown_known(conversation_id);
                INSERT OR IGNORE INTO countdown_known (conversation_id, sender_account, client_id, created_at)
                  SELECT d.conversation_id, d.sender_account, d.client_id, m.server_at
                  FROM countdown d LEFT JOIN message m ON m.id = d.message_id;
                CREATE TRIGGER countdown_remember_insert AFTER INSERT ON countdown BEGIN
                  INSERT OR IGNORE INTO countdown_known (conversation_id, sender_account, client_id, created_at)
                  VALUES (
                    NEW.conversation_id,
                    NEW.sender_account,
                    NEW.client_id,
                    (SELECT server_at FROM message WHERE id = NEW.message_id)
                  );
                END;
                CREATE TRIGGER countdown_remember_server_at AFTER UPDATE OF server_at ON message
                  WHEN NEW.server_at IS NOT NULL BEGIN
                  UPDATE countdown_known
                  SET created_at = NEW.server_at
                  WHERE conversation_id = NEW.conversation_id
                    AND client_id = NEW.client_id
                    AND sender_account = (SELECT account_id FROM contact WHERE id = NEW.author_id);
                END;
                """)
        }
        m.registerMigration("countdown-journal") { db in
            // The countdowns' durable action log, suppression cuts, chat leave counters and
            // per-account read watermarks. `countdown_suppressed` moves into `countdown_cut`.
            try db.execute(sql: """
                CREATE TABLE countdown_action (
                  account_tag TEXT NOT NULL,
                  lc INTEGER NOT NULL,
                  key TEXT NOT NULL,
                  client_id BLOB NOT NULL,
                  value INTEGER NOT NULL,
                  moment_ms INTEGER,
                  tapped_at_ms INTEGER NOT NULL,
                  sent_state INTEGER NOT NULL,
                  sent_seq INTEGER,
                  post_end INTEGER NOT NULL DEFAULT 0,
                  unread INTEGER NOT NULL DEFAULT 0,
                  from_row INTEGER NOT NULL DEFAULT 0,
                  expires_at_ms INTEGER NOT NULL,
                  target_conversation_id TEXT,
                  target_sender TEXT,
                  target_client_id TEXT,
                  PRIMARY KEY (account_tag, lc)
                ) WITHOUT ROWID;
                CREATE INDEX countdown_action_by_key ON countdown_action (account_tag, key, lc);
                CREATE UNIQUE INDEX countdown_action_client ON countdown_action (account_tag, client_id);
                CREATE INDEX countdown_action_unread ON countdown_action (account_tag, key) WHERE unread = 1;
                CREATE INDEX countdown_action_expiry ON countdown_action (expires_at_ms);

                CREATE TABLE countdown_account_meta (
                  account_tag TEXT PRIMARY KEY,
                  read_lc INTEGER NOT NULL DEFAULT -1,
                  full_read_lc INTEGER NOT NULL DEFAULT -1
                ) WITHOUT ROWID;

                CREATE TABLE countdown_cut (
                  account_tag TEXT NOT NULL,
                  key TEXT NOT NULL,
                  cut_lc INTEGER NOT NULL,
                  provisional_at_ms INTEGER,
                  expires_at_ms INTEGER NOT NULL,
                  PRIMARY KEY (account_tag, key)
                ) WITHOUT ROWID;

                CREATE TABLE countdown_chat_cut (
                  account_tag TEXT NOT NULL,
                  conversation_server_id TEXT NOT NULL,
                  leaves_seen INTEGER NOT NULL DEFAULT 0,
                  leaves_cut INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (account_tag, conversation_server_id)
                ) WITHOUT ROWID;

                ALTER TABLE countdown_local ADD COLUMN stop_lc INTEGER;
                ALTER TABLE countdown_local ADD COLUMN cant_rem_applied_lc INTEGER;
                ALTER TABLE countdown_card_local ADD COLUMN seen_lc INTEGER;
                ALTER TABLE outbox ADD COLUMN countdown_action_lc INTEGER;
                ALTER TABLE countdown_event ADD COLUMN author_device TEXT;

                UPDATE countdown_local SET stop_lc = 0 WHERE stop_mark = 1 AND stop_lc IS NULL;
                UPDATE countdown_card_local SET seen_lc = seen_drain WHERE seen_drain IS NOT NULL AND seen_lc IS NULL;
                """)

            // Keyed by `CountdownBody.key`, with the retention of the message's `server_at` (else
            // `sent_at`).
            let suppressedRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, d.sender_account, d.client_id, coalesce(m.server_at, m.sent_at, 0) AS base_at
                    FROM countdown_suppressed s
                    JOIN countdown d ON d.message_id = s.message_id
                    JOIN conversation c ON c.id = d.conversation_id
                    JOIN message m ON m.id = d.message_id
                    """
            )
            let cutRetention = Int64(clamping: CountdownChoices.unreadAndCutRetentionMs)
            for row in suppressedRows {
                guard let conversationID = ID16(uuidString: row["server_id"] as String),
                      let sender = ID16(uuidString: row["sender_account"] as String),
                      let client = ID16(blob: row["client_id"] as Data)
                else { continue }
                let key = CountdownBody.key(conversation: conversationID, sender: sender, clientID: client)
                let baseAt = max(Int64(0), (row["base_at"] as Int64?) ?? 0)
                let expiresAt = baseAt <= Int64.max - cutRetention ? baseAt + cutRetention : Int64.max
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO countdown_cut (account_tag, key, cut_lc, provisional_at_ms, expires_at_ms)
                        VALUES ('', ?, 0, NULL, ?)
                        """,
                    arguments: [key, expiresAt]
                )
            }
            try db.execute(sql: """
                DROP TRIGGER IF EXISTS countdown_suppress_left;
                DROP TRIGGER IF EXISTS countdown_suppress_blocked;
                DROP TABLE IF EXISTS countdown_suppressed;
                """)

            // Pending countdown reactions already in `outbox` become `countdown_action` rows with
            // `account_tag = ''`, linked by `outbox.countdown_action_lc`, so they follow the
            // sampled-clock gate, `lc` ordering, dispatch expiry check and selection.
            let pendingCountdownReactions = try Row.fetchAll(
                db,
                sql: """
                    SELECT o.id, o.client_id, o.content, o.created_at,
                           c.server_id, d.sender_account, d.client_id AS target_client_id, d.duration_s,
                           m.server_at, m.sent_at
                    FROM outbox o
                    JOIN countdown d ON d.message_id = o.message_id
                    JOIN conversation c ON c.id = d.conversation_id
                    JOIN message m ON m.id = d.message_id
                    WHERE o.kind = ? AND o.state IN (?, ?, ?)
                      AND o.countdown_action_lc IS NULL AND d.void = 0
                    ORDER BY o.id ASC
                    """,
                arguments: [
                    StoredOutboxKind.reaction.rawValue,
                    StoredOutboxState.waiting.rawValue,
                    StoredOutboxState.ready.rawValue,
                    StoredOutboxState.sealed.rawValue,
                ]
            )
            var nextMigratedLc = CountdownChoices.initialLc
            var maxMigratedLcByKey: [String: Int64] = [:]
            for row in pendingCountdownReactions {
                let outboxID: Int64 = row["id"]
                guard let clientBlob = row["client_id"] as Data?,
                      let contentBlob = row["content"] as Data?,
                      let conversationID = ID16(uuidString: row["server_id"] as String),
                      let sender = ID16(uuidString: row["sender_account"] as String),
                      let targetClient = ID16(blob: row["target_client_id"] as Data),
                      let content = try? JSONDecoder().decode(OutboxContent.self, from: contentBlob),
                      case .reaction(_, _, let emoji, let remove)? = try? Body.parse(content.body)
                else { continue }
                let answer = CountdownBody.answer(inBody: content.body, emoji: emoji, remove: remove)
                let encodedValue: Int64 = switch answer {
                case nil: 0
                case .going: 1
                case .late: 2
                case .out: 3
                }
                let key = CountdownBody.key(conversation: conversationID, sender: sender, clientID: targetClient)
                let lc = nextMigratedLc
                nextMigratedLc += 1
                let tappedAtMs = UInt64(max(Int64(0), (row["created_at"] as Int64?) ?? 0))
                let durationS = UInt64(max(Int64(0), (row["duration_s"] as Int64?) ?? 0))
                let expiresAtMs: UInt64
                if let startRaw = (row["server_at"] as Int64?) ?? (row["sent_at"] as Int64?), startRaw > 0 {
                    let startMs = UInt64(startRaw)
                    let durationMsMul = durationS.multipliedReportingOverflow(by: 1_000)
                    let endSum = durationMsMul.overflow
                        ? (partialValue: UInt64.max, overflow: true)
                        : startMs.addingReportingOverflow(durationMsMul.partialValue)
                    expiresAtMs = CountdownActionStore.heldExpiresAtMs(endServerMs: endSum.overflow ? UInt64.max : endSum.partialValue)
                } else {
                    expiresAtMs = CountdownActionStore.unreadAndCutExpiresAtMs(from: tappedAtMs)
                }
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO countdown_action (
                          account_tag, lc, key, client_id, value, moment_ms, tapped_at_ms,
                          sent_state, sent_seq, post_end, unread, from_row, expires_at_ms,
                          target_conversation_id, target_sender, target_client_id
                        ) VALUES ('', ?, ?, ?, ?, NULL, ?, 0, NULL, 0, 0, 0, ?, NULL, NULL, NULL)
                        """,
                    arguments: [
                        lc,
                        key,
                        clientBlob,
                        encodedValue,
                        Int64(clamping: tappedAtMs),
                        Int64(clamping: expiresAtMs),
                    ]
                )
                if db.changesCount > 0 {
                    try db.execute(
                        sql: "UPDATE outbox SET countdown_action_lc = ? WHERE id = ?",
                        arguments: [lc, outboxID]
                    )
                    maxMigratedLcByKey[key] = max(maxMigratedLcByKey[key] ?? lc, lc)
                }
            }
            for (key, maxLc) in maxMigratedLcByKey {
                try db.execute(
                    sql: "UPDATE countdown_cut SET cut_lc = max(cut_lc, ?) WHERE account_tag = '' AND key = ?",
                    arguments: [maxLc, key]
                )
            }
        }
        m.registerMigration("m20.gallery") { db in
            // An index per kind, the addresses found in a chat's messages, and the user's pins.
            try db.execute(sql: MessagesEngine.gallerySchema)
        }
        m.registerMigration("m21.gallery-pin-time") { db in
            // ms since 1970; NULL is unknown, older than any known time. Synced and phone-only pins
            // then stay in order across devices.
            try db.execute(sql: "ALTER TABLE gallery_pin ADD COLUMN pinned_at INTEGER")
        }
        m.registerMigration("m22.countdown-unsent-seq") { db in
            // The retract envelope's server `seq` when a countdown message is unsent. The
            // one-running-countdown-per-chat rule needs it to judge whether an unsend came before a
            // later countdown; an unsent row with NULL counts as unsent before any later one, so it
            // never blocks one.
            try db.execute(sql: "ALTER TABLE countdown ADD COLUMN unsent_seq INTEGER")
        }
        m.registerMigration("m23.countdown-short-label") { db in
            // The Live Activity's short text for a long countdown message, made by the on-device
            // model, and the words it was made from: an edit of the message makes a new one. NULL
            // until made. Local only.
            try db.execute(sql: "ALTER TABLE countdown ADD COLUMN short_label TEXT")
            try db.execute(sql: "ALTER TABLE countdown ADD COLUMN short_label_source TEXT")
        }
        m.registerMigration("m24.plain-team") { db in
            // A text from Plain Team keeps its `team` mark, shown only while Plain Team's key is
            // the one the app ships. Idempotent: a development build may have applied it under an
            // older name.
            let hasTeam = try Row.fetchAll(db, sql: "PRAGMA table_info(message)").contains { ($0["name"] as String?) == "team" }
            if !hasTeam { try db.execute(sql: "ALTER TABLE message ADD COLUMN team TEXT") }
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS team_send (
                  client_id BLOB PRIMARY KEY,
                  state INTEGER NOT NULL,
                  at INTEGER NOT NULL
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("m25.empty-chat-list-time") { db in
            // Every list time is read again (`MessagesEngine.listTime`): a chat whose only message
            // was deleted or taken back still held that message's time. Idempotent.
            try MessagesEngine.repairListTimes(in: db)
        }
        m.registerMigration("m26.friends-and-deletes") { db in
            // As the server last listed them (`GET /v1/friends`, wire §8 "Friends"): a friend whose
            // chat was deleted is still one, on every phone.
            //
            // And the deletes of each chat this phone knows of, by the chat's server id (the row
            // may not exist yet on a new phone). The delete's id (`delete_id` in its sync,
            // `cleared_by` in the settings record; empty for an old sender's) tells a new delete
            // from one applied before, whatever its cutoff, and a chat this phone makes again
            // starts past the cutoff.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS friend (
                  account_id TEXT PRIMARY KEY,
                  handle TEXT NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS chat_delete (
                  conversation TEXT NOT NULL,
                  delete_id TEXT NOT NULL,
                  through INTEGER NOT NULL DEFAULT 0,
                  PRIMARY KEY (conversation, delete_id)
                ) WITHOUT ROWID;
                """)
            // By the server's clock: a block of Plain Team made on another phone drops what the
            // server took from then on (`withdrawTeamBodies`).
            try db.execute(sql: "ALTER TABLE team_send ADD COLUMN server_at INTEGER")
        }
        m.registerMigration("m27.package-mentions") { db in
            // By the code's key, never synced; every message with a code's digits waits to be read
            // once.
            try db.execute(sql: MessagesEngine.packageMentionSchema)
        }
        m.registerMigration("m28.reaction-evidence") { db in
            // Someone else's reaction keeps its signed envelope for 30 days, as a message does
            // (`message_evidence`), so Report can send it; a reaction without one is not
            // reportable.
            try db.execute(sql: "ALTER TABLE reaction ADD COLUMN evidence BLOB")
            try db.execute(sql: "ALTER TABLE reaction ADD COLUMN keep_until INTEGER")
        }
        m.registerMigration("m29.queue-count") { db in
            // Places of two queues tell apart by the queue's count (S6.7); 0 is before there were
            // counts. Triggers, so it also counts under a build that does not know of it.
            let now = "(SELECT CAST(CAST(value AS TEXT) AS INTEGER) FROM engine_value WHERE key = 'queue.count')"
            try db.setEngineValue("queue.count", Data("1".utf8))
            try db.execute(sql: """
                CREATE TRIGGER queue_begins AFTER UPDATE OF queue_committed ON account WHEN NEW.queue_committed < OLD.queue_committed BEGIN
                  UPDATE engine_value SET value = CAST(CAST(\(now) + 1 AS TEXT) AS BLOB) WHERE key = 'queue.count';
                  -- A number of the queue before; the server names its retired prekeys again.
                  UPDATE own_prekey SET watermark = NULL WHERE watermark IS NOT NULL;
                END;
                """)
            for table in ["held_envelope", "held_commit"] {
                try db.execute(sql: """
                    ALTER TABLE \(table) ADD COLUMN queue_count INTEGER NOT NULL DEFAULT 0;
                    CREATE TRIGGER \(table)_queue_count AFTER INSERT ON \(table) BEGIN
                      UPDATE \(table) SET queue_count = \(now) WHERE id = NEW.id;
                    END;
                    """)
            }
        }
        m.registerMigration("m30.upload-parts") { db in
            // S12.7. Triggers, so an id is also kept when a message goes with its rows, or under a
            // build that does not know of parts.
            try db.execute(sql: """
                ALTER TABLE attachment ADD COLUMN whole_cut INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE attachment ADD COLUMN replaced INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE upload_end (server_id TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID;
                CREATE TRIGGER attachment_upload_ad AFTER DELETE ON attachment
                  WHEN old.direction = 1 AND old.state IN (10, 11) AND old.server_id IS NOT NULL BEGIN
                  INSERT OR IGNORE INTO upload_end (server_id) VALUES (old.server_id);
                END;
                CREATE TRIGGER attachment_upload_au AFTER UPDATE OF server_id ON attachment
                  WHEN old.direction = 1 AND old.state IN (10, 11) AND old.server_id IS NOT NULL AND new.server_id IS NOT old.server_id BEGIN
                  INSERT OR IGNORE INTO upload_end (server_id) VALUES (old.server_id);
                END;
                """)
        }
        // Long keeping (S13.2): a far key is replaced a week after the server took it, and a chat
        // may hold six times as much, which is counted at each row it holds.
        m.registerMigration("m31.long-keeping") { db in
            try db.execute(sql: "ALTER TABLE own_prekey ADD COLUMN taken_at INTEGER")
            try db.execute(sql: "CREATE INDEX held_envelope_on_conversation ON held_envelope(conversation_server_id, reason)")
        }
        // What waits is counted at each row that comes to wait (S6.1), from these alone: a row's own
        // page holds its message.
        m.registerMigration("m32.held-room") { db in
            try db.execute(sql: """
                ALTER TABLE held_envelope ADD COLUMN membership_version INTEGER;
                DROP INDEX IF EXISTS held_envelope_on_conversation;
                DROP INDEX IF EXISTS held_envelope_on_sender;
                CREATE INDEX held_envelope_on_conversation ON held_envelope(conversation_server_id, reason, sender_account, sender_device);
                CREATE INDEX held_envelope_on_version ON held_envelope(conversation_server_id, membership_version);
                CREATE INDEX held_envelope_on_sender ON held_envelope(sender_account, sender_device, client_id);
                CREATE INDEX held_commit_on_actor ON held_commit(actor_account, conversation_server_id);
                """)
        }
        // What a send was sealed from never outlives its message (S6.6, S6.6a): triggers, so no write
        // that ends one can leave it behind. Those of its reactions and copies go with it.
        m.registerMigration("m33.ask-again") { db in
            try db.execute(sql: """
                ALTER TABLE sent_audience ADD COLUMN notify INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE sent_audience ADD COLUMN asked_at INTEGER;
                ALTER TABLE sent_audience ADD COLUMN answered_at INTEGER;
                CREATE INDEX sent_record_on_target ON sent_record(target_client_id) WHERE target_client_id IS NOT NULL;
                CREATE INDEX sent_audience_on_asked ON sent_audience(asked_at) WHERE asked_at IS NOT NULL;
                CREATE INDEX sent_audience_on_answered ON sent_audience(answered_at) WHERE answered_at IS NOT NULL;
                CREATE INDEX receive_failure_to_ask ON receive_failure(at) WHERE result = 0 AND message_id IS NOT NULL;
                """)
            for (name, event) in [
                ("ad", "AFTER DELETE ON message"),
                ("unsent", "AFTER UPDATE OF state ON message WHEN NEW.state = 4"),
                ("renewed", "AFTER UPDATE OF client_id ON message WHEN NEW.client_id != OLD.client_id"),
            ] {
                try db.execute(sql: """
                    CREATE TRIGGER sent_record_\(name) \(event) BEGIN
                      DELETE FROM sent_record WHERE client_id = OLD.client_id AND conversation_id = OLD.conversation_id;
                      DELETE FROM sent_record WHERE target_client_id = OLD.client_id AND conversation_id = OLD.conversation_id;
                    END;
                    """)
            }
        }
        // A photo whose message is here before its object (S12.1), and the devices that take one.
        m.registerMigration("m34.awaited-photo") { db in
            try db.execute(sql: """
                ALTER TABLE attachment ADD COLUMN later INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE attachment ADD COLUMN object_n INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE attachment ADD COLUMN asked_at INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE attachment ADD COLUMN asks INTEGER NOT NULL DEFAULT 0;
                CREATE INDEX attachment_on_awaited ON attachment(message_id) WHERE later = 1 AND object_n = 0;
                CREATE TABLE device_can (
                  device_id TEXT PRIMARY KEY NOT NULL,
                  account_id TEXT NOT NULL,
                  later INTEGER NOT NULL,
                  told_at INTEGER NOT NULL,
                  denied_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                CREATE INDEX device_can_on_account ON device_can(account_id);
                """)
        }
        return m
    }

    /// Creating and migrating it when needed (S3, S4.2, S4.3).
    static func open(directory: URL) throws -> MessagesStore {
        guard resetMarker(in: directory) == .absent else { throw StoreResetOwed() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        // S3.2: protected until first unlock, so a locked phone can still finish a batch.
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let path = directory.appending(path: "messages.sqlite").path
        let pool = try DatabasePool(path: path, label: "Plain.Messages") { db in
            // S4.3: unsend and delete must remove the text from the file.
            try db.execute(sql: "PRAGMA secure_delete = ON")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        // S4.3: once acknowledged, the server deletes the envelope; a commit lost to an OS crash
        // would be a message lost for good.
        try pool.bootstrapWrite { db in try db.execute(sql: "PRAGMA synchronous = FULL") }
        try migrator.migrate(pool)
        #if os(iOS)
        for suffix in ["", "-wal", "-shm"] {
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path + suffix)
        }
        #endif
        return MessagesStore(writer: pool, directory: directory)
    }

    static func inMemory() throws -> MessagesStore {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try migrator.migrate(db)
        return MessagesStore(writer: db, directory: nil)
    }

    private init(writer: any DatabaseWriter, directory: URL?) {
        self.writer = writer
        self.directory = directory
    }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.read(body)
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.write(body)
    }

    func write<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        do { return try await writer.write(body) } catch { WriteFailures.note(site, error); throw error }
    }

    /// Only for writes whose loss leaves nothing wrong (a hint, a cache, a cursor that is moved
    /// again); every other write passes its error up. Nil when it failed; the failure is reported
    /// under `site`.
    @discardableResult
    func attempt<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> T? {
        do { return try await writer.write(body) } catch { WriteFailures.note(site, error); return nil }
    }

    func attemptReporting<T: Sendable>(_ site: StaticString, _ body: @escaping @Sendable (Database) throws -> T) async -> Result<T, any Error> {
        do { return .success(try await writer.write(body)) } catch { WriteFailures.note(site, error); return .failure(error) }
    }

    /// False while a reader still needs the log.
    func wipeLog() async -> Bool {
        (try? await writer.writeWithoutTransaction { db in try db.checkpoint(.truncate) }) != nil
    }

    func close() { try? writer.close() }

    /// Read synchronously: only while the store opens.
    func storedAccountID() throws -> String? {
        try writer.bootstrapRead { db in
            try String.fetchOne(db, sql: "SELECT account_id FROM account WHERE id = 1")
        }
    }
}

/// A write that had to commit did not (already reported): the work that needed it waits and is
/// tried again.
struct StoreWriteFailed: Error {}

// MARK: - Values

enum StoredConversationState: Int64 { case active = 0, request = 1, left = 2, deleted = 3, unverifiable = 4 }

enum StoredMessageKind: Int64 {
    case text = 0, media = 1, card = 2, system = 3, undecryptable = 4
    /// A kind this build does not know (protocol §9, "needs a newer version").
    case unsupported = 5
    /// A document (`file`).
    case file = 6
}

/// `attachment.state` (storage §12).
enum StoredAttachmentState: Int64 {
    case remote = 0, downloading = 1, stored = 2, failed = 3, expired = 4, deleted = 5
    case local = 10, uploading = 11, finalized = 12, cancelled = 14
}

/// `attachment.kind` (storage §5).
enum StoredAttachmentKind: Int64 { case photo = 0, video = 1, cardImage = 2, avatar = 3, file = 4 }

enum StoredMessageState: Int64 { case queued = 0, sent = 1, failed = 2, received = 3, unsent = 4 }

enum StoredOutboxKind: Int64 {
    case message = 0, edit = 1, unsend = 2, reaction = 3, receipt = 4, control = 5
    /// A request for messages that did not open, or the answer to one: behind everything else, and only
    /// with Plain in front.
    case repair = 6
}

enum StoredOutboxState: Int64 {
    case waiting = 0, ready = 1, sealed = 2, failed = 3, expired = 4, accepted = 5
    /// A photo or file message whose items are still going up: it becomes `ready` once every one is
    /// finalized. Never released by an accept.
    case uploading = 6
}

enum StoredContactState: Int64 { case known = 0, accepted = 1, blocked = 2, deleted = 3 }

/// Stored as JSON in `outbox.content`.
struct OutboxContent: Codable, Sendable, Equatable {
    enum Audience: String, Codable, Sendable {
        case everyone
        /// The other members' devices and the own devices (edit, unsend).
        case members
        /// One account's devices only (a receipt to a message's sender).
        case account
        /// The other members' devices, not the own and not a blocked account's (a group's `read`).
        case others
        case own
    }

    var body: Data
    var envelopeClass: UInt8
    var audience: Audience
    /// For `.account`.
    var toAccount: String?
    /// For `.others`: the other members when it was queued. Someone added later never gets it.
    var toAccounts: [String]?
    /// A `repair`'s one device, of `toAccount`.
    var toDevice: String?
    /// For an answer: the client id of the send it repeats. Its body is made when it is sealed, so
    /// what was unsent or deleted by then is in no row of the outbox.
    var resend: String?
    var replyClientID: String?
    var replyAuthor: String?
    /// A reaction's target author gets `quiet`; everyone else `none`.
    var quietAccount: String?
    /// An unsend's `retract_seq`.
    var retractSeq: UInt64?
    /// Accounts whose handle the text mentions: they get `ping`.
    var pingAccounts: [String] = []
    /// A `profile` that goes with a message of this account's: it may go to a DM that still waits
    /// for its accept (`MessagesEngine.mayPost`).
    var withMessage: Bool?
    /// What the bundle tells the server of a countdown (messages-api.md "Countdowns").
    var countdownStart: Wire.BundleRequest.CountdownStart?
    var countdownChange: Wire.BundleRequest.CountdownChange?
    /// The membership version an edit's ranges were checked at, kept for its acknowledgement.
    var mentionVersion: UInt64?
    /// The own reaction row a reaction replaced on this phone, as last confirmed: one refused for
    /// good puts it back. Nil when there was none or it is not known.
    var previousReaction: PreviousReaction?

    var reply: ReplyTarget? {
        guard let c = replyClientID.flatMap(ID16.init(uuidString:)), let a = replyAuthor.flatMap(ID16.init(uuidString:)) else { return nil }
        return ReplyTarget(clientID: c, senderAccount: a)
    }

    struct PreviousReaction: Codable, Sendable, Equatable {
        /// Nil: a confirmed removal.
        var emoji: String?
        var clientID: Data
        var seq: Int64
        var sentAt: Int64
    }
}

/// Beside the row's indexed text columns (`message.card_data`).
struct StoredCardData: Codable, Sendable, Equatable {
    var handle: String?
    var video: Bool?
    var durationMs: UInt64?
    var imageAspect: Double?
    var thumb: Data?
    var attachmentRowID: Int64?
    /// Present: a mention card by its body. `page` as sent is checked again wherever it is used.
    var mention: Bool?
    var page: String?

    var cardMention: CardMention? { mention == true ? CardMention(page: page) : nil }
}

/// A `system` row (`message.card_data`): a group's new name or its new photo, never both.
struct StoredNotice: Codable, Sendable, Equatable {
    /// Empty when it was cleared.
    var renamed: String?
    /// The SHA-256 of its bytes (hex); empty when it was removed.
    var photo: String?
    /// The same name (or photo) as the line before it (sent again to someone added): kept, so the
    /// lines stay right whatever order the names come in, and never shown (the message window
    /// leaves out rows whose JSON holds `"repeated":true`).
    var repeated: Bool?
}

extension ID16 {
    /// Stored as 16-byte blobs (S5 "Value encoding").
    init?(blob: Data?) {
        guard let blob, let id = ID16(blob) else { return nil }
        self = id
    }
}

/// `u32 length || first || second` (`contact.device_list`, `membership_change.change`).
enum SignedBlob {
    static func encode(_ first: Data, _ second: Data) -> Data {
        var w = ByteWriter(capacity: 4 + first.count + second.count)
        w.u32(UInt32(first.count))
        w.bytes(first)
        w.bytes(second)
        return w.data
    }

    static func decode(_ blob: Data) -> (Data, Data)? {
        var r = ByteReader(blob)
        guard let n = try? r.u32(), let first = try? r.bytes(Int(n)), let second = try? r.bytes(r.remaining) else { return nil }
        return (first, second)
    }
}

extension Database {
    func int(_ sql: String, _ arguments: StatementArguments = []) throws -> Int64? {
        try Int64.fetchOne(self, sql: sql, arguments: arguments)
    }

    func engineValue(_ key: String) throws -> Data? {
        try Data.fetchOne(self, sql: "SELECT value FROM engine_value WHERE key = ?", arguments: [key])
    }

    func setEngineValue(_ key: String, _ value: Data?) throws {
        if let value {
            try execute(sql: "INSERT INTO engine_value (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", arguments: [key, value])
        } else {
            try execute(sql: "DELETE FROM engine_value WHERE key = ?", arguments: [key])
        }
    }

    /// How often this phone's queue has begun, the present one included. The `queue_begins` trigger
    /// raises it when `queue_committed` goes back.
    func queueCount() throws -> Int64 {
        try engineValue("queue.count").flatMap { Int64(String(decoding: $0, as: UTF8.self)) } ?? 1
    }

    func contactID(_ account: ID16, nowMs: UInt64) throws -> Int64 {
        if let id = try int("SELECT id FROM contact WHERE account_id = ?", [account.uuidString]) { return id }
        try execute(sql: "INSERT INTO contact (account_id, updated_at) VALUES (?, ?)", arguments: [account.uuidString, Int64(nowMs)])
        return lastInsertedRowID
    }

    func conversationRowID(_ conversation: ID16) throws -> Int64? {
        try int("SELECT id FROM conversation WHERE server_id = ?", [conversation.uuidString])
    }
}
