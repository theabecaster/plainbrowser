// D1 reads and the mapping from rows to wire objects. Parameterised SQL only.
import { siteHost } from "./keys";
import type { Message, Thread, ThreadKind, ThreadState, ThreadSummary } from "./types";

export const PAGE_LIMIT = 50; // messages per history page, and listed threads per site
export const CATCH_UP_CHUNK = 100; // messages per D1 read while a socket catches up

interface ThreadRow {
  id: string;
  kind: "site" | "page" | "dm";
  site: string | null;
  display_url: string | null;
  title: string | null;
  listed: number;
  visibility: "public" | "private";
  state: ThreadState;
  created_at: number;
  last_msg_at: number;
  msg_count: number;
  poster_count: number;
  site_blocked?: number;
}

interface MessageRow {
  seq: number;
  body: string | null;
  created_at: number;
  reply_to: number | null;
  deleted_at: number | null;
  hidden: number;
  author_id: string | null;
  handle: string | null;
  author_deleted_at: number | null;
}

const THREAD_COLUMNS = `t.id, t.kind, t.site, t.display_url, t.title, t.listed, t.visibility, t.state,
  t.created_at, t.last_msg_at, t.msg_count, t.poster_count`;

// A site is blocked when its key or its host is on the list (`github.com` covers its repos).
const SITE_BLOCKED = `EXISTS (SELECT 1 FROM blocked_sites b WHERE b.site = t.site OR b.site =
  CASE WHEN instr(t.site, '/') > 0 THEN substr(t.site, 1, instr(t.site, '/') - 1) ELSE t.site END)`;

// Public threads only: there is no membership check yet, so anything else is not found.
const PUBLIC = `t.visibility = 'public' AND t.kind IN ('site', 'page')`;

const MESSAGE_SELECT = `SELECT m.seq, m.body, m.created_at, m.reply_to, m.deleted_at, m.hidden,
  u.id AS author_id, u.handle, u.deleted_at AS author_deleted_at
  FROM messages m LEFT JOIN users u ON u.id = m.author_id`;

export function toSummary(row: ThreadRow): ThreadSummary {
  return {
    id: row.id,
    kind: row.kind as ThreadKind,
    site: row.site ?? "",
    title: row.title,
    displayUrl: row.display_url,
    lastMessageAt: row.last_msg_at,
    messageCount: row.msg_count,
    posterCount: row.poster_count,
  };
}

export function toThread(row: ThreadRow): Thread {
  return { ...toSummary(row), state: row.state, listed: row.listed === 1, createdAt: row.created_at };
}

export function toMessage(row: MessageRow): Message {
  const deleted = row.deleted_at !== null;
  const authorGone = row.author_id === null || row.handle === null || row.author_deleted_at !== null;
  return {
    seq: row.seq,
    // A deleted message names nobody and says nothing.
    author: deleted || authorGone ? null : { id: row.author_id as string, handle: row.handle as string },
    body: deleted ? null : row.body,
    createdAt: row.created_at,
    replyTo: row.reply_to,
    deleted,
    hidden: row.hidden === 1,
  };
}

export interface SiteListing {
  blocked: boolean;
  siteThread: ThreadSummary | null;
  threads: ThreadSummary[];
  pageHashes: { h: string; id: string }[];
}

/** Everything GET /v1/s/{site} answers, in one round trip. */
export async function readSite(db: D1Database, site: string): Promise<SiteListing> {
  const [blocked, siteThread, listed, hashes] = await db.batch([
    db.prepare(`SELECT 1 FROM blocked_sites WHERE site = ?1 OR site = ?2 LIMIT 1`).bind(site, siteHost(site)),
    db.prepare(`SELECT ${THREAD_COLUMNS} FROM threads t
      WHERE t.site = ?1 AND t.kind = 'site' AND ${PUBLIC} AND t.state <> 'removed' LIMIT 1`).bind(site),
    db.prepare(`SELECT ${THREAD_COLUMNS} FROM threads t
      WHERE t.site = ?1 AND t.listed = 1 AND t.kind = 'page' AND ${PUBLIC} AND t.state <> 'removed'
      ORDER BY t.last_msg_at DESC LIMIT ?2`).bind(site, PAGE_LIMIT),
    // The contract: "every live page thread on the site, listed or not".
    db.prepare(`SELECT t.url_hash AS h, t.id FROM threads t
      WHERE t.site = ?1 AND t.kind = 'page' AND ${PUBLIC} AND t.state = 'live'`).bind(site),
  ]);
  if (!blocked || !siteThread || !listed || !hashes) throw new Error("D1 batch returned too few results");
  if (blocked.results.length > 0) return { blocked: true, siteThread: null, threads: [], pageHashes: [] };
  const siteRow = (siteThread.results as unknown as ThreadRow[])[0];
  return {
    blocked: false,
    siteThread: siteRow ? toSummary(siteRow) : null,
    threads: (listed.results as unknown as ThreadRow[]).map(toSummary),
    pageHashes: hashes.results as unknown as { h: string; id: string }[],
  };
}

export type ThreadAccess =
  | { ok: true; thread: Thread }
  | { ok: false; code: "not_found" | "removed" | "blocked_site" };

function access(row: ThreadRow | undefined): ThreadAccess {
  if (!row || row.visibility !== "public" || (row.kind !== "site" && row.kind !== "page")) {
    return { ok: false, code: "not_found" };
  }
  if (row.site_blocked === 1) return { ok: false, code: "blocked_site" };
  if (row.state === "removed") return { ok: false, code: "removed" };
  return { ok: true, thread: toThread(row) };
}

const THREAD_BY_ID = `SELECT ${THREAD_COLUMNS}, ${SITE_BLOCKED} AS site_blocked FROM threads t WHERE t.id = ?1`;

/** A thread for reading, or why it cannot be read. */
export async function readThread(db: D1Database, id: string): Promise<ThreadAccess> {
  return access((await db.prepare(THREAD_BY_ID).bind(id).first<ThreadRow>()) ?? undefined);
}

export interface HistoryPage {
  access: ThreadAccess;
  messages: Message[];
  hasMore: boolean;
}

/**
 * The thread and one page of its history, in one round trip: the newest `limit` messages under
 * `before` (all of them when `before` is null), ascending by seq.
 */
export async function readHistory(db: D1Database, id: string, before: number | null, limit: number): Promise<HistoryPage> {
  const under = before ?? Number.MAX_SAFE_INTEGER;
  const [thread, page] = await db.batch([
    db.prepare(THREAD_BY_ID).bind(id),
    db.prepare(`${MESSAGE_SELECT} WHERE m.thread_id = ?1 AND m.seq < ?2 ORDER BY m.seq DESC LIMIT ?3`).bind(id, under, limit + 1),
  ]);
  if (!thread || !page) throw new Error("D1 batch returned too few results");
  const result = access((thread.results as unknown as ThreadRow[])[0]);
  if (!result.ok) return { access: result, messages: [], hasMore: false };
  const rows = page.results as unknown as MessageRow[];
  const hasMore = rows.length > limit;
  return { access: result, messages: rows.slice(0, limit).reverse().map(toMessage), hasMore };
}

/** Up to `limit` messages after `after`, ascending: a socket's catch-up, one chunk at a time. */
export async function readAfter(db: D1Database, id: string, after: number, limit = CATCH_UP_CHUNK): Promise<Message[]> {
  const { results } = await db
    .prepare(`${MESSAGE_SELECT} WHERE m.thread_id = ?1 AND m.seq > ?2 ORDER BY m.seq ASC LIMIT ?3`)
    .bind(id, after, limit)
    .all<MessageRow>();
  return results.map(toMessage);
}
