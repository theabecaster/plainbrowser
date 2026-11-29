// Rows for tests. Every test makes its own site and ids, so tests never see each other's data.
import { env, exports } from "cloudflare:workers";

const ALNUM = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

export function threadId(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(10));
  return Array.from(bytes, (b) => ALNUM[b % ALNUM.length]).join("");
}

export function uniqueSite(): string {
  return `t${crypto.randomUUID().slice(0, 8)}.example`;
}

export async function urlHash(site: string, pathKey: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${site}\n${pathKey}`));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

export async function addUser(handle = `u${crypto.randomUUID().slice(0, 8)}`, deletedAt: number | null = null): Promise<string> {
  const id = crypto.randomUUID();
  await env.DB.prepare(`INSERT INTO users (id, handle, created_at, handle_changed_at, deleted_at) VALUES (?1, ?2, 1, 1, ?3)`)
    .bind(id, handle, deletedAt)
    .run();
  return id;
}

export interface ThreadInput {
  site: string;
  kind?: "site" | "page";
  pathKey?: string;
  listed?: boolean;
  state?: "live" | "locked" | "removed";
  title?: string | null;
  displayUrl?: string | null;
  lastMsgAt?: number;
  posterCount?: number;
}

export async function addThread(input: ThreadInput): Promise<string> {
  const id = threadId();
  const kind = input.kind ?? "page";
  const pathKey = kind === "site" ? "" : (input.pathKey ?? `/${id}`);
  await env.DB.prepare(
    `INSERT INTO threads (id, kind, site, path_key, url_hash, display_url, title, listed, visibility, state,
       created_at, last_msg_at, poster_count)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'public', ?9, 1000, ?10, ?11)`,
  )
    .bind(
      id,
      kind,
      input.site,
      pathKey,
      await urlHash(input.site, pathKey),
      input.displayUrl ?? null,
      input.title ?? null,
      input.listed ? 1 : 0,
      input.state ?? "live",
      input.lastMsgAt ?? 1000,
      input.posterCount ?? 0,
    )
    .run();
  return id;
}

export async function addDirectThread(): Promise<string> {
  const id = threadId();
  await env.DB.prepare(
    `INSERT INTO threads (id, kind, visibility, created_at, last_msg_at) VALUES (?1, 'dm', 'private', 1, 1)`,
  )
    .bind(id)
    .run();
  return id;
}

export interface MessageInput {
  body?: string;
  authorId?: string | null;
  replyTo?: number | null;
  deleted?: boolean;
  hidden?: boolean;
}

/**
 * Appends messages the way the write path will: next seq, counters bumped in the same batch. A
 * deleted one keeps its body here, to prove the reads never send it.
 */
export async function addMessages(thread: string, inputs: MessageInput[]): Promise<number[]> {
  const row = await env.DB.prepare(`SELECT last_seq FROM threads WHERE id = ?1`).bind(thread).first<{ last_seq: number }>();
  let seq = row?.last_seq ?? 0;
  const statements: D1PreparedStatement[] = [];
  const seqs: number[] = [];
  for (const m of inputs) {
    seq += 1;
    seqs.push(seq);
    const deleted = m.deleted ?? false;
    statements.push(
      env.DB.prepare(
        `INSERT INTO messages (thread_id, seq, author_id, client_id, body, created_at, reply_to, deleted_at, hidden)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)`,
      ).bind(thread, seq, m.authorId ?? null, crypto.randomUUID(), m.body ?? `message ${seq}`, 1000 + seq, m.replyTo ?? null, deleted ? 2000 : null, m.hidden ? 1 : 0),
      env.DB.prepare(
        `UPDATE threads SET last_seq = ?2, msg_count = msg_count + ?3, last_msg_at = ?4 WHERE id = ?1`,
      ).bind(thread, seq, deleted ? 0 : 1, 1000 + seq),
    );
  }
  if (statements.length > 0) await env.DB.batch(statements);
  return seqs;
}

export async function blockSite(site: string): Promise<void> {
  await env.DB.prepare(`INSERT INTO blocked_sites (site, reason, created_at) VALUES (?1, 'owner', 1)`).bind(site).run();
}

export function get(path: string, init?: RequestInit): Promise<Response> {
  return exports.default.fetch(`https://chat.test${path}`, init);
}

export async function getJson<T = any>(path: string): Promise<{ status: number; body: T; response: Response }> {
  const response = await get(path);
  return { status: response.status, body: (await response.json()) as T, response };
}
