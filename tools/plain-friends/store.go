package main

// SQLite state (team mode, docs/research/team-friend-design.md §8.2): one
// file on the service's volume holds the friend's protocol state (keys,
// session, cursor, conversations, pins, device keys, replay records) and
// the team tables (team_store.go). The test friends keep their JSON file.
//
// The protocol state is written by what changed: State marks each
// conversation, pin, device key and replay record it touches, and saveDB
// writes those rows and the small core record in one transaction. A
// failed save is FATAL, as for the JSON file (stream.go, saveFailed).

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	_ "modernc.org/sqlite" // pure Go SQLite, no cgo (docs/decisions.md, "Plain Team: SQLite")

	"plainbrowser.com/plain-friends/proto"
)

// openDB opens (and creates) the SQLite file at path: WAL (Litestream
// replicates it), full sync, a busy timeout so the operator commands and
// the bot share the file, and immediate write transactions.
func openDB(path string) (*sql.DB, error) {
	dsn := "file:" + path + "?_txlock=immediate" +
		"&_pragma=busy_timeout(10000)&_pragma=journal_mode(WAL)&_pragma=synchronous(FULL)&_pragma=foreign_keys(ON)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(4)
	db.SetConnMaxIdleTime(time.Minute)
	if err := migrate(db); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

// openDBReadOnly opens an existing file for reading only: it makes no file and
// runs no migration, and SQLite refuses every write.
func openDBReadOnly(path string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?mode=ro&_pragma=busy_timeout(10000)&_pragma=query_only(ON)")
	if err != nil {
		return nil, err
	}
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

// migrations are applied in order; PRAGMA user_version counts them.
var migrations = []string{
	// 1: protocol state and the team tables.
	`
CREATE TABLE friend_core (name TEXT PRIMARY KEY, v BLOB NOT NULL);
CREATE TABLE friend_convs (name TEXT NOT NULL, id TEXT NOT NULL, v BLOB NOT NULL, PRIMARY KEY (name, id));
CREATE TABLE friend_pins (name TEXT NOT NULL, account TEXT NOT NULL, v BLOB NOT NULL, PRIMARY KEY (name, account));
CREATE TABLE friend_keys (name TEXT NOT NULL, k TEXT NOT NULL, key BLOB NOT NULL, PRIMARY KEY (name, k));
CREATE TABLE friend_replay (name TEXT NOT NULL, k TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (name, k));

-- The outbox: every message Plain Team sends, written with its client id
-- before the first try. lane 0 (answers, Abe's replies, "fixed" lines) goes
-- before lane 1 (greetings). bundle is the last sealed bundle, sent again
-- as it is after a crash.
CREATE TABLE outbox (
  key TEXT PRIMARY KEY,           -- dedup key: welcome-<account>, answer-<q id>, reply-<id>, fixed-<report>
  client_id TEXT NOT NULL UNIQUE,
  account TEXT NOT NULL,          -- the person
  device TEXT NOT NULL DEFAULT '',-- one device only (team_a), '' for the account's
  kind TEXT NOT NULL,             -- welcome, answer, reply, fixed
  lane INTEGER NOT NULL,
  body BLOB NOT NULL,
  bundle BLOB,
  state TEXT NOT NULL,            -- pending, sent, skipped, failed
  created INTEGER NOT NULL,
  expires INTEGER NOT NULL DEFAULT 0, -- unix ms; 0 none (answers expire with their question)
  next_at INTEGER NOT NULL DEFAULT 0,
  tries INTEGER NOT NULL DEFAULT 0,
  done_at INTEGER NOT NULL DEFAULT 0,
  seq INTEGER NOT NULL DEFAULT 0,
  note TEXT NOT NULL DEFAULT ''
);
CREATE INDEX outbox_due ON outbox (state, lane, next_at, created);
CREATE INDEX outbox_account ON outbox (account);

-- Reports and messages to Abe (team_report, legacy text).
CREATE TABLE reports (
  num INTEGER PRIMARY KEY AUTOINCREMENT, -- the report number in mail and commands
  id TEXT NOT NULL UNIQUE,                -- the app's uuid (legacy: the envelope's client id)
  account TEXT NOT NULL,
  device TEXT NOT NULL,
  conv TEXT NOT NULL,
  legacy INTEGER NOT NULL DEFAULT 0,
  subject TEXT NOT NULL,
  words TEXT NOT NULL,
  version TEXT NOT NULL DEFAULT '',
  build INTEGER NOT NULL DEFAULT 0,
  ios TEXT NOT NULL DEFAULT '',
  device_class TEXT NOT NULL DEFAULT '',
  lang TEXT NOT NULL DEFAULT '',
  contact INTEGER NOT NULL DEFAULT 0,
  created INTEGER NOT NULL,     -- unix ms (the bot's clock when filed)
  day TEXT NOT NULL,            -- UTC day filed, for the limits
  state TEXT NOT NULL,          -- open, closed
  closed_at INTEGER NOT NULL DEFAULT 0,
  fixed_in INTEGER NOT NULL DEFAULT 0,
  group_id INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX reports_account ON reports (account, day);
CREATE INDEX reports_day ON reports (day);
CREATE INDEX reports_state ON reports (state, created);

-- Refused reports still count once a day per person (the limit lines) and
-- are never mailed; only their ids are kept, for dedup.
CREATE TABLE report_ids (id TEXT PRIMARY KEY, account TEXT NOT NULL, at INTEGER NOT NULL);

-- Abe's replies, each also an outbox row.
CREATE TABLE replies (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  report_num INTEGER NOT NULL,
  account TEXT NOT NULL,
  kind TEXT NOT NULL,           -- reply, fixed
  text TEXT NOT NULL,
  place TEXT NOT NULL DEFAULT '',
  outbox_key TEXT NOT NULL,
  created INTEGER NOT NULL
);
CREATE INDEX replies_report ON replies (report_num);
CREATE INDEX replies_account ON replies (account);

-- Confirmed groups (only the operator makes them).
CREATE TABLE report_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, created INTEGER NOT NULL, fixed_in INTEGER NOT NULL DEFAULT 0);

-- The mail queue. A row is written with its idempotency key before the
-- first try and stays until sent (or failed past 3 days, then listed once).
CREATE TABLE mail (
  key TEXT PRIMARY KEY,         -- Resend's Idempotency-Key
  kind TEXT NOT NULL,           -- report, digest
  report_num INTEGER NOT NULL DEFAULT 0,
  account TEXT NOT NULL DEFAULT '',
  subject TEXT NOT NULL,
  body TEXT NOT NULL,
  state TEXT NOT NULL,          -- queued (waits for the digest), ready, sent, failed
  created INTEGER NOT NULL,
  first_try INTEGER NOT NULL DEFAULT 0,
  next_at INTEGER NOT NULL DEFAULT 0,
  tries INTEGER NOT NULL DEFAULT 0,
  sent_at INTEGER NOT NULL DEFAULT 0,
  listed INTEGER NOT NULL DEFAULT 0, -- a failed one was named in a digest
  note TEXT NOT NULL DEFAULT ''
);
CREATE INDEX mail_state ON mail (state, next_at);
CREATE INDEX mail_account ON mail (account);

-- Mail sent per UTC day (kept apart from the rows, which a purge deletes).
CREATE TABLE mail_days (day TEXT PRIMARY KEY, sent INTEGER NOT NULL);

-- Small values: the last digest day, the last deletion check, notes.
CREATE TABLE team_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL);

-- Accounts that wrote in their DM (the welcome is skipped for them).
CREATE TABLE wrote (account TEXT PRIMARY KEY, at INTEGER NOT NULL);
`,
	// 2: review round 1 (Codex): attempts that may have been sent, which
	// mails a digest holds, questions waiting for the assistant, and the
	// wall time of each outbox row (the replica gate).
	`
ALTER TABLE mail ADD COLUMN ambiguous INTEGER NOT NULL DEFAULT 0;
CREATE TABLE digest_members (digest_key TEXT NOT NULL, mail_key TEXT NOT NULL, account TEXT NOT NULL,
  PRIMARY KEY (digest_key, mail_key));
CREATE INDEX digest_members_account ON digest_members (account);
CREATE TABLE questions (
  id TEXT PRIMARY KEY, account TEXT NOT NULL, device TEXT NOT NULL, text TEXT NOT NULL, lang TEXT NOT NULL,
  provider TEXT NOT NULL, build INTEGER NOT NULL, epoch INTEGER NOT NULL,
  deadline INTEGER NOT NULL,     -- unix ms: the question's one deadline (team.go, questionDeadline)
  state TEXT NOT NULL            -- pending, asking, done (text emptied)
);
CREATE INDEX questions_state ON questions (state, deadline);
ALTER TABLE outbox ADD COLUMN wall INTEGER NOT NULL DEFAULT 0; -- unix ms, the real clock, when written
`,
	// 3: review round 2: the day an attempt's place was taken from (its
	// refund goes back there), and when the server took a question.
	`
ALTER TABLE mail ADD COLUMN res_day TEXT NOT NULL DEFAULT '';
ALTER TABLE questions ADD COLUMN received INTEGER NOT NULL DEFAULT 0;
`,
	// 4: the eval path (team_eval.go), dev server only: a question's eval
	// object (NULL for every other question), and grade requests waiting
	// for the grader.
	`
ALTER TABLE questions ADD COLUMN eval TEXT;
CREATE TABLE eval_grades (
  id TEXT PRIMARY KEY, account TEXT NOT NULL, device TEXT NOT NULL,
  body BLOB NOT NULL,            -- the validated team_eval_grade body
  state TEXT NOT NULL,           -- pending, grading
  created INTEGER NOT NULL
);
`,
	// 5: the owner reads and answers every chat (team_chats.go): the reading
	// log (30 days), the operator's audit (30 days) and the welcomes that say so.
	`
CREATE TABLE chat_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  account TEXT NOT NULL,
  qid TEXT NOT NULL,             -- the question's id; '' for the owner's replies
  role TEXT NOT NULL,            -- person, automatic, ai, owner
  text TEXT NOT NULL,
  place TEXT NOT NULL DEFAULT '',
  at INTEGER NOT NULL,           -- unix ms: when it was said (the app's time, clamped)
  created INTEGER NOT NULL       -- unix ms: when the bot wrote it (retention runs on it)
);
CREATE UNIQUE INDEX chat_log_turn ON chat_log (account, qid, role) WHERE qid != '';
CREATE INDEX chat_log_account ON chat_log (account, created);
CREATE INDEX chat_log_created ON chat_log (created);
CREATE TABLE chat_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at INTEGER NOT NULL,
  operator TEXT NOT NULL,
  account TEXT NOT NULL,         -- '' once the account is deleted (the row stays)
  action TEXT NOT NULL           -- list, show, reply
);
CREATE INDEX chat_audit_at ON chat_audit (action, at);
CREATE INDEX chat_audit_account ON chat_audit (account);
-- The account was sent the welcome that says Abe can read the chat: key is the
-- outbox row that carried it (welcome-<account> or notice2-<account>).
CREATE TABLE chat_notice (account TEXT PRIMARY KEY, key TEXT NOT NULL, at INTEGER NOT NULL);
`,
	// 6: device details on request (team.go, onDevice): whether the asking
	// build can show the device card, and for the follow-up after a choice,
	// the question (the ask) it answers.
	`
ALTER TABLE questions ADD COLUMN can INTEGER NOT NULL DEFAULT 0;
ALTER TABLE questions ADD COLUMN follow TEXT NOT NULL DEFAULT '';
`,
	// 7: the flag log (team_flags.go): a flagged question's reading-log row
	// says why, and with the answer's metadata; else a row with metadata only
	// (no words, no account), kept 30 days.
	`
ALTER TABLE chat_log ADD COLUMN flag TEXT NOT NULL DEFAULT '';      -- reply, wrong, abe (comma-joined)
ALTER TABLE chat_log ADD COLUMN reason TEXT NOT NULL DEFAULT '';    -- checks:<category>, refusal, wrong, send_to_abe...
ALTER TABLE chat_log ADD COLUMN flag_meta TEXT NOT NULL DEFAULT ''; -- JSON: articles, build, lang, prompt, categories
ALTER TABLE chat_log ADD COLUMN flag_at INTEGER NOT NULL DEFAULT 0; -- unix ms: the last flag
CREATE INDEX chat_log_flagged ON chat_log (flag_at) WHERE flag != '';
CREATE TABLE flag_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at INTEGER NOT NULL,           -- unix ms: when it was flagged (retention runs on it)
  flag TEXT NOT NULL,
  reason TEXT NOT NULL,
  meta TEXT NOT NULL             -- JSON, as chat_log.flag_meta
);
CREATE INDEX flag_log_at ON flag_log (at);
`,
	// 8: the devices that ever sent a team_* body (a build with Plain Team's
	// anchor), so plain text from them never gets the old-build line
	// (team_oldbuild.go).
	`
CREATE TABLE team_devices (device TEXT PRIMARY KEY, at INTEGER NOT NULL);
`,
	// 9: a question from a build with no consent card (provider "auto",
	// owner 2026-12-17): when nothing is sent for it, a fixed line goes.
	`
ALTER TABLE questions ADD COLUMN auto INTEGER NOT NULL DEFAULT 0;
`,
	// 10: a confirmed group's public-safe title, the owner's words (feedback
	// group confirm --title): an open group's title is a problem the team
	// knows about (team_known.go).
	`
ALTER TABLE report_groups ADD COLUMN title TEXT NOT NULL DEFAULT '';
`,
	// 11: the AI card comes back (team-ai-consent, 2026-12-20). The owner:
	// "take them already talking to it as the allow". Every account that
	// had written to Plain Team when this bot first started counts as
	// allowed: the snapshot is taken here, once, and allowEarlyWriters turns
	// each row into a yes and deletes it (team_consent.go). An account that
	// writes later is not in it: it gets the card.
	`
CREATE TABLE allow_backfill (account TEXT PRIMARY KEY);
INSERT INTO allow_backfill (account) SELECT account FROM wrote;
`,
}

func migrate(db *sql.DB) error {
	var v int
	if err := db.QueryRow(`PRAGMA user_version`).Scan(&v); err != nil {
		return err
	}
	for i := v; i < len(migrations); i++ {
		tx, err := db.Begin()
		if err != nil {
			return err
		}
		if _, err := tx.Exec(migrations[i]); err != nil {
			tx.Rollback()
			return fmt.Errorf("migration %d: %w", i+1, err)
		}
		if _, err := tx.Exec(fmt.Sprintf(`PRAGMA user_version = %d`, i+1)); err != nil {
			tx.Rollback()
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
	}
	if v > len(migrations) {
		return fmt.Errorf("the database is at version %d, newer than this build (%d)", v, len(migrations))
	}
	return nil
}

// dirtySet names what changed since the last save (SQLite state only).
type dirtySet struct {
	convs  map[proto.ID]bool
	pins   map[proto.ID]bool
	keys   map[string]bool
	replay map[string]bool
}

func (s *State) touchConv(id proto.ID) {
	if s.db == nil {
		return
	}
	if s.dirty.convs == nil {
		s.dirty.convs = map[proto.ID]bool{}
	}
	s.dirty.convs[id] = true
}

// dropConv forgets a conversation.
func (s *State) dropConv(id proto.ID) {
	delete(s.Convs, id)
	s.touchConv(id)
}

func (s *State) touchPin(a proto.ID) {
	if s.db == nil {
		return
	}
	if s.dirty.pins == nil {
		s.dirty.pins = map[proto.ID]bool{}
	}
	s.dirty.pins[a] = true
}

func (s *State) touchKey(k string) {
	if s.db == nil {
		return
	}
	if s.dirty.keys == nil {
		s.dirty.keys = map[string]bool{}
	}
	s.dirty.keys[k] = true
}

func (s *State) touchReplay(k string) {
	if s.db == nil {
		return
	}
	if s.dirty.replay == nil {
		s.dirty.replay = map[string]bool{}
	}
	s.dirty.replay[k] = true
}

// core is the State without its large maps.
func (s *State) core() ([]byte, error) {
	c := *s
	c.Convs, c.Pins, c.Keys, c.Replay = nil, nil, nil, nil
	c.db, c.dirty = nil, dirtySet{}
	return json.Marshal(&c)
}

// saveDB writes the core record and every touched row in one transaction.
// The marks are cleared only after the commit, so a failed save leaves
// them for the next try (which the FATAL stop makes a restart).
func (s *State) saveDB() error {
	core, err := s.core()
	if err != nil {
		return err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`INSERT INTO friend_core (name, v) VALUES (?, ?) ON CONFLICT (name) DO UPDATE SET v = excluded.v`, s.Name, core); err != nil {
		return err
	}
	for id := range s.dirty.convs {
		c := s.Convs[id]
		if c == nil {
			if _, err := tx.Exec(`DELETE FROM friend_convs WHERE name = ? AND id = ?`, s.Name, id.String()); err != nil {
				return err
			}
			continue
		}
		b, err := json.Marshal(c)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO friend_convs (name, id, v) VALUES (?, ?, ?) ON CONFLICT (name, id) DO UPDATE SET v = excluded.v`,
			s.Name, id.String(), b); err != nil {
			return err
		}
	}
	for a := range s.dirty.pins {
		p := s.Pins[a]
		if p == nil {
			if _, err := tx.Exec(`DELETE FROM friend_pins WHERE name = ? AND account = ?`, s.Name, a.String()); err != nil {
				return err
			}
			continue
		}
		b, err := json.Marshal(p)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO friend_pins (name, account, v) VALUES (?, ?, ?) ON CONFLICT (name, account) DO UPDATE SET v = excluded.v`,
			s.Name, a.String(), b); err != nil {
			return err
		}
	}
	for k := range s.dirty.keys {
		key, ok := s.Keys[k]
		if !ok {
			if _, err := tx.Exec(`DELETE FROM friend_keys WHERE name = ? AND k = ?`, s.Name, k); err != nil {
				return err
			}
			continue
		}
		if _, err := tx.Exec(`INSERT INTO friend_keys (name, k, key) VALUES (?, ?, ?) ON CONFLICT (name, k) DO UPDATE SET key = excluded.key`,
			s.Name, k, key); err != nil {
			return err
		}
	}
	for k := range s.dirty.replay {
		at, ok := s.Replay[k]
		if !ok {
			if _, err := tx.Exec(`DELETE FROM friend_replay WHERE name = ? AND k = ?`, s.Name, k); err != nil {
				return err
			}
			continue
		}
		if _, err := tx.Exec(`INSERT INTO friend_replay (name, k, at) VALUES (?, ?, ?) ON CONFLICT (name, k) DO UPDATE SET at = excluded.at`,
			s.Name, k, at); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.dirty = dirtySet{}
	return nil
}

// loadStateDB reads a friend's state from SQLite (a new one if none).
func loadStateDB(db *sql.DB, name string) (*State, error) {
	s := &State{Name: name, db: db}
	var core []byte
	err := db.QueryRow(`SELECT v FROM friend_core WHERE name = ?`, name).Scan(&core)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		s.init()
		return s, nil
	case err != nil:
		return nil, err
	}
	if err := json.Unmarshal(core, s); err != nil {
		return nil, err
	}
	s.db, s.Name = db, name
	s.init()
	if s.Keys == nil {
		s.Keys = map[string][]byte{}
	}
	rows, err := db.Query(`SELECT id, v FROM friend_convs WHERE name = ?`, name)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id string
		var v []byte
		if err := rows.Scan(&id, &v); err != nil {
			rows.Close()
			return nil, err
		}
		cid, err := proto.ParseID(id)
		if err != nil {
			rows.Close()
			return nil, err
		}
		c := &ConvState{}
		if err := json.Unmarshal(v, c); err != nil {
			rows.Close()
			return nil, err
		}
		if c.Names == nil {
			c.Names = map[string]string{}
		}
		s.Convs[cid] = c
	}
	rows.Close()
	rows, err = db.Query(`SELECT account, v FROM friend_pins WHERE name = ?`, name)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var a string
		var v []byte
		if err := rows.Scan(&a, &v); err != nil {
			rows.Close()
			return nil, err
		}
		id, err := proto.ParseID(a)
		if err != nil {
			rows.Close()
			return nil, err
		}
		p := &proto.Pin{}
		if err := json.Unmarshal(v, p); err != nil {
			rows.Close()
			return nil, err
		}
		if err := p.Load(); err != nil {
			rows.Close()
			return nil, err
		}
		s.Pins[id] = p
	}
	rows.Close()
	rows, err = db.Query(`SELECT k, key FROM friend_keys WHERE name = ?`, name)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var k string
		var key []byte
		if err := rows.Scan(&k, &key); err != nil {
			rows.Close()
			return nil, err
		}
		s.Keys[k] = key
	}
	rows.Close()
	rows, err = db.Query(`SELECT k, at FROM friend_replay WHERE name = ?`, name)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var k string
		var at int64
		if err := rows.Scan(&k, &at); err != nil {
			rows.Close()
			return nil, err
		}
		s.Replay[k] = at
	}
	rows.Close()
	return s, rows.Err()
}
