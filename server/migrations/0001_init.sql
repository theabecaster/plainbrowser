-- Plain chat: the first schema (docs/research/site-chat.md, section 7).
-- Times are integers, milliseconds since 1970. Booleans are 0 or 1.
-- Phase 1 reads threads, messages, users and blocked_sites. The other tables are here now so the
-- write path (phase 2) and direct messages (phase 5) need no rework.

-- A Plain identity. The handle is what others see.
CREATE TABLE users (
  id                TEXT    PRIMARY KEY,
  handle            TEXT    NOT NULL UNIQUE COLLATE NOCASE,
  created_at        INTEGER NOT NULL,
  handle_changed_at INTEGER NOT NULL,
  -- Account deletion: the row stays (messages keep their place), the handle is shown as nobody.
  deleted_at        INTEGER
);

-- How a user signs in. One user may have several (Apple, a passkey, Google).
CREATE TABLE identities (
  provider      TEXT    NOT NULL CHECK (provider IN ('apple', 'passkey', 'google')),
  subject       TEXT    NOT NULL,               -- Apple/Google `sub`, or the passkey credential id
  user_id       TEXT    NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  created_at    INTEGER NOT NULL,
  public_key    BLOB,                           -- passkeys only
  sign_count    INTEGER,                        -- passkeys only
  refresh_token TEXT,                           -- Apple only: revoked on account deletion
  PRIMARY KEY (provider, subject)
);
CREATE INDEX identities_user ON identities (user_id);

-- A conversation. Site and page threads are public; a direct message (phase 5) is private.
CREATE TABLE threads (
  -- NOT NULL: SQLite lets a TEXT primary key be NULL, and a CHECK on NULL passes.
  id           TEXT    NOT NULL PRIMARY KEY CHECK (length(id) = 10 AND id NOT GLOB '*[^0-9A-Za-z]*'),
  kind         TEXT    NOT NULL CHECK (kind IN ('site', 'page', 'dm')),
  site         TEXT,                            -- site key; null for a direct message
  path_key     TEXT,                            -- opaque, as the app sent it; '' for the site
                                                -- thread; null for a direct message
  url_hash     TEXT    UNIQUE,                  -- sha256(site + "\n" + path_key), lowercase hex
  display_url  TEXT,                            -- null when the address must not be published
  title        TEXT,
  listed       INTEGER NOT NULL DEFAULT 0 CHECK (listed IN (0, 1)),
  visibility   TEXT    NOT NULL DEFAULT 'public' CHECK (visibility IN ('public', 'private')),
  state        TEXT    NOT NULL DEFAULT 'live' CHECK (state IN ('live', 'locked', 'removed')),
  created_by   TEXT    REFERENCES users(id) ON DELETE SET NULL,
  created_at   INTEGER NOT NULL,
  last_msg_at  INTEGER NOT NULL,
  -- Counters, kept by the write path in the same batch as each message (reads never COUNT(*)).
  last_seq     INTEGER NOT NULL DEFAULT 0,      -- highest seq handed out
  msg_count    INTEGER NOT NULL DEFAULT 0,      -- messages not deleted
  poster_count INTEGER NOT NULL DEFAULT 0,      -- distinct people who posted
  CHECK (
    -- IS NOT NULL on every column a branch compares: a CHECK that is NULL passes in SQLite.
    (kind = 'site' AND site IS NOT NULL AND path_key IS NOT NULL AND path_key = ''
      AND url_hash IS NOT NULL AND visibility = 'public')
    OR (kind = 'page' AND site IS NOT NULL AND path_key IS NOT NULL AND path_key <> ''
      AND length(CAST(path_key AS BLOB)) <= 2048 AND url_hash IS NOT NULL AND visibility = 'public')
    OR (kind = 'dm' AND site IS NULL AND path_key IS NULL AND url_hash IS NULL
      AND visibility = 'private' AND listed = 0)
  )
);
-- GET /v1/s/{site} reads three things; each has an index that holds only the rows it may return,
-- so a site's removed, locked or unlisted history is never scanned (store.ts, test/plans.test.ts).
-- The site thread: one per site.
CREATE UNIQUE INDEX threads_site_thread ON threads (site)
  WHERE kind = 'site' AND visibility = 'public' AND state <> 'removed';
-- Listed page threads, newest activity first.
CREATE INDEX threads_site_listed ON threads (site, last_msg_at DESC)
  WHERE kind = 'page' AND visibility = 'public' AND state <> 'removed' AND listed = 1;
-- pageHashes: every page thread not removed, newest activity first. Covering: it also holds the
-- columns its condition names, which SQLite would otherwise read from the table.
CREATE INDEX threads_site_hashes ON threads (site, last_msg_at DESC, url_hash, id, kind, visibility, state)
  WHERE kind = 'page' AND visibility = 'public' AND state <> 'removed';
-- "Threads you started" (phase 3 reads the user's threads through members as well).
CREATE INDEX threads_created_by ON threads (created_by);

CREATE TABLE messages (
  thread_id      TEXT    NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
  seq            INTEGER NOT NULL CHECK (seq >= 1),
  author_id      TEXT    REFERENCES users(id) ON DELETE SET NULL,
  client_id      TEXT,                          -- the app's UUID: a retried post is not posted twice
  body           TEXT,                          -- null once deleted
  created_at     INTEGER NOT NULL,
  reply_to       INTEGER,                       -- a top-level message's seq in the same thread
  deleted_at     INTEGER,                       -- by its author or by moderation
  hidden         INTEGER NOT NULL DEFAULT 0 CHECK (hidden IN (0, 1)),
  removed_reason TEXT,                          -- set when moderation removed it (with deleted_at)
  PRIMARY KEY (thread_id, seq),
  UNIQUE (author_id, client_id),
  FOREIGN KEY (thread_id, reply_to) REFERENCES messages (thread_id, seq)
);

-- Who is in a thread: posters of public threads, both people of a direct message.
CREATE TABLE members (
  thread_id     TEXT    NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
  user_id       TEXT    NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role          TEXT    NOT NULL DEFAULT 'member' CHECK (role IN ('member', 'owner')),
  joined_at     INTEGER NOT NULL,
  first_seq     INTEGER,                        -- the member's first post; set once (poster_count)
  last_read_seq INTEGER NOT NULL DEFAULT 0,
  muted         INTEGER NOT NULL DEFAULT 0 CHECK (muted IN (0, 1)),
  left_at       INTEGER,
  PRIMARY KEY (thread_id, user_id)
);
-- "Your threads".
CREATE INDEX members_user ON members (user_id, thread_id);

CREATE TABLE blocks (
  user_id    TEXT    NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  blocked_id TEXT    NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (user_id, blocked_id)
);

CREATE TABLE reports (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  thread_id   TEXT    NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
  seq         INTEGER,                          -- null: the whole thread
  reporter_id TEXT    REFERENCES users(id) ON DELETE SET NULL,
  reason      TEXT    NOT NULL,
  created_at  INTEGER NOT NULL,
  resolved_at INTEGER,
  resolution  TEXT
);
-- One report per person per message (or per thread, seq 0).
CREATE UNIQUE INDEX reports_once ON reports (reporter_id, thread_id, ifnull(seq, 0));
-- The review queue.
CREATE INDEX reports_open ON reports (resolved_at, created_at);

CREATE TABLE push_tokens (
  token       TEXT    PRIMARY KEY,
  user_id     TEXT    NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  environment TEXT    NOT NULL CHECK (environment IN ('sandbox', 'production')),
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL
);
CREATE INDEX push_tokens_user ON push_tokens (user_id);

-- Sites with no chat: the owner opted out, or a blocked category. One exact site key; a block
-- never spreads to other sites.
CREATE TABLE blocked_sites (
  site       TEXT    PRIMARY KEY,
  reason     TEXT    NOT NULL CHECK (reason IN ('owner', 'category')),
  created_at INTEGER NOT NULL
);

-- Moderation, in order. The id is the operation's version: it only rises (AUTOINCREMENT never
-- reuses one), so a site's room can ignore a delayed older operation. The moderation path
-- (phase 2) inserts a row, calls the room with its id, writes D1, then sets done_at; on a
-- restart it repeats every row without done_at, oldest first (README, "Moderation").
CREATE TABLE moderation_actions (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  action     TEXT    NOT NULL CHECK (action IN ('remove_thread', 'reopen_thread', 'block_site', 'unblock_site')),
  site       TEXT    NOT NULL,                  -- the room
  thread_id  TEXT,                              -- for the thread actions
  created_at INTEGER NOT NULL,
  done_at    INTEGER,
  CHECK ((action IN ('remove_thread', 'reopen_thread')) = (thread_id IS NOT NULL))
);
CREATE INDEX moderation_actions_open ON moderation_actions (id) WHERE done_at IS NULL;
