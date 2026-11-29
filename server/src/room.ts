// One Durable Object per site: the live sockets of that site's threads (site-chat.md, section 7).
//
// The server replays nothing on a socket (the app subscribes, then fetches), so admission is:
// refuse if closed, full or too busy, check the thread in D1 (within a deadline), check again,
// accept, send here. Nothing awaits between the second check and the accept.
//
// The room is the authority for "closed". It keeps removed threads and its site's block in its
// own SQLite storage, read synchronously, each with the version of the moderation operation
// that set it (moderation_actions.id in D1). An operation applies only if its version is newer
// than the stored one, so a delayed or repeated older call never undoes a newer one.
// Moderation calls the room BEFORE its D1 write (README, "Moderation").
//
// Presence: a new socket hears its own count at once; the others hear changes from one pass
// per room, run by an alarm at most every PRESENCE_DELAY_MS, and only when their count changed.
import { DurableObject } from "cloudflare:workers";
import { errorResponse } from "./http";
import {
  ADMISSION_DEADLINE_MS,
  ADMISSION_READ_LIMIT,
  FULL_RETRY_AFTER_S,
  PRESENCE_DELAY_MS,
  SITE_SOCKET_LIMIT,
  THREAD_SOCKET_LIMIT,
  TRANSPORT_LIMIT,
} from "./limits";
import { readThread, type ThreadAccess } from "./store";
import type { LiveFrame } from "./types";

/** What each socket carries across hibernation. Its tag is the thread id. */
interface Attachment {
  thread: string;
  /** The last `here` count the socket was sent. */
  here: number;
}

/** The Worker's request to the room. Not reachable from outside: only the Worker holds the stub. */
export function connectRequest(thread: string): Request {
  return new Request(`https://room.internal/connect?thread=${thread}`, { headers: { Upgrade: "websocket" } });
}

export class SiteRoom extends DurableObject<Env> {
  /** The limits and the test seams are fields so tests can lower or break them. */
  limits = { thread: THREAD_SOCKET_LIMIT, site: SITE_SOCKET_LIMIT, transports: TRANSPORT_LIMIT, reads: ADMISSION_READ_LIMIT };
  deadlineMs = ADMISSION_DEADLINE_MS;
  load: (thread: string) => Promise<ThreadAccess> = (thread) => readThread(this.env.DB, thread);
  armAlarm: () => Promise<void> = async () => {
    // After an eviction the in-memory flag is gone, but the alarm is not: never push it later.
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + PRESENCE_DELAY_MS);
  };

  /** Admission D1 reads not yet settled. A permit is held until its read settles, even after
   *  the admission gave up at its deadline, so slow reads cannot pile up past the budget. */
  private reading = 0;
  private presenceScheduled = false;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    migrate(ctx.storage);
  }

  /** Opens a socket on one thread. */
  override async fetch(request: Request): Promise<Response> {
    const thread = new URL(request.url).searchParams.get("thread");
    if (request.headers.get("Upgrade") !== "websocket" || !thread) return errorResponse("bad_request");
    const closed = this.closedRefusal(thread);
    if (closed) return closed;
    // A full room, or too many reads unsettled, answers without touching D1.
    if (this.reading >= this.limits.reads || this.isFull(thread)) return full();

    let access: ThreadAccess;
    try {
      access = await deadline(this.permitted(() => this.load(thread)), this.deadlineMs);
    } catch {
      return errorResponse("internal"); // D1 failed or was too slow; a late answer accepts nothing
    }
    if (!access.ok) return errorResponse(access.code);

    // No await from here on: a close or a connection that entered during the read counts now.
    const closedNow = this.closedRefusal(thread);
    if (closedNow) return closedNow;
    if (this.isFull(thread)) return full();
    const [client, server] = Object.values(new WebSocketPair()) as [WebSocket, WebSocket];
    this.ctx.acceptWebSocket(server, [thread]);
    const here = this.count(thread);
    server.serializeAttachment({ thread, here } satisfies Attachment);
    send(server, { type: "here", count: here });
    this.schedulePresence();
    return new Response(null, { status: 101, webSocket: client });
  }

  /**
   * The write path's broadcast (phase 2), in the order it is called; the write path keeps that
   * order (README). A removal goes through closeThread, which carries its version: a `removed`
   * state here is refused (false) and sends nothing.
   */
  async publish(thread: string, frame: LiveFrame): Promise<boolean> {
    if (frame.type === "state" && frame.state === "removed") return false;
    for (const ws of this.ctx.getWebSockets(thread)) send(ws, frame);
    return true;
  }

  /** Moderation removes a thread (before its D1 write). False when a newer operation won. */
  async closeThread(thread: string, version: number): Promise<boolean> {
    const applied = this.setRemoved(thread, version, true);
    if (this.isRemoved(thread)) {
      for (const ws of this.ctx.getWebSockets(thread)) {
        send(ws, { type: "state", state: "removed" });
        close(ws, 1000, "removed");
      }
    }
    return applied;
  }

  async reopenThread(thread: string, version: number): Promise<boolean> {
    return this.setRemoved(thread, version, false);
  }

  /** Moderation blocks this room's site (before its D1 write). False when a newer one won. */
  async closeSite(version: number): Promise<boolean> {
    const applied = this.setBlocked(version, true);
    if (this.isBlocked()) for (const ws of this.ctx.getWebSockets()) close(ws, 1000, "blocked");
    return applied;
  }

  async unblockSite(version: number): Promise<boolean> {
    return this.setBlocked(version, false);
  }

  /** The count of open sockets on a thread ("3 here"). */
  async here(thread: string): Promise<number> {
    return this.count(thread);
  }

  /** The app sends only protocol pings, which the runtime answers without waking the room. */
  override async webSocketMessage(ws: WebSocket): Promise<void> {
    close(ws, 1008, "no frames");
    this.schedulePresence();
  }

  /** The peer closed: complete the handshake (required for hibernatable sockets). */
  override async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    if (code >= 1000 && code < 5000 && ![1004, 1005, 1006, 1015].includes(code)) close(ws, code, reason);
    else close(ws);
    this.schedulePresence();
  }

  override async webSocketError(ws: WebSocket, _error: unknown): Promise<void> {
    close(ws, 1011, "error");
    this.schedulePresence();
  }

  override async alarm(): Promise<void> {
    this.presenceScheduled = false;
    this.presencePass();
  }

  /** Each open socket hears its thread's count if it changed. */
  private presencePass(): void {
    const counts = new Map<string, number>();
    for (const ws of this.ctx.getWebSockets()) {
      if (ws.readyState !== WebSocket.OPEN) continue;
      const a = ws.deserializeAttachment() as Attachment;
      const count = counts.get(a.thread) ?? this.count(a.thread);
      counts.set(a.thread, count);
      if (count === a.here) continue;
      send(ws, { type: "here", count });
      ws.serializeAttachment({ ...a, here: count } satisfies Attachment);
    }
  }

  /** Arms the presence alarm; three failed tries and the pass runs now instead. */
  private schedulePresence(): void {
    if (this.presenceScheduled) return;
    this.presenceScheduled = true;
    void (async () => {
      for (let attempt = 0; attempt < 3; attempt++) {
        try {
          return await this.armAlarm();
        } catch {
          // try again
        }
      }
      this.presenceScheduled = false;
      this.presencePass();
    })();
  }

  /** Runs `read` holding one read permit, released exactly once when the read settles. */
  private permitted<T>(read: () => Promise<T>): Promise<T> {
    this.reading += 1;
    const settled = Promise.resolve().then(read);
    void settled.then(
      () => (this.reading -= 1),
      () => (this.reading -= 1),
    );
    return settled;
  }

  private closedRefusal(thread: string): Response | null {
    if (this.isBlocked()) return errorResponse("blocked_site");
    if (this.isRemoved(thread)) return errorResponse("removed");
    return null;
  }

  /**
   * One pass over the room's sockets: all attached transports (closing ones hold runtime
   * resources), and open ones for the site; the thread's open count comes from its tag.
   */
  private isFull(thread: string): boolean {
    const all = this.ctx.getWebSockets();
    let open = 0;
    for (const ws of all) if (isOpen(ws)) open += 1;
    return all.length >= this.limits.transports || open >= this.limits.site || this.count(thread) >= this.limits.thread;
  }

  /** Open sockets only: a closing one no longer holds a place in `here` or the thread limit. */
  private count(thread: string): number {
    return this.ctx.getWebSockets(thread).filter(isOpen).length;
  }

  private isRemoved(thread: string): boolean {
    return this.ctx.storage.sql.exec(`SELECT 1 FROM removed WHERE thread = ? AND removed = 1`, thread).toArray().length > 0;
  }

  private isBlocked(): boolean {
    return this.ctx.storage.sql.exec(`SELECT 1 FROM block WHERE blocked = 1`).toArray().length > 0;
  }

  private setRemoved(thread: string, version: number, removed: boolean): boolean {
    const cursor = this.ctx.storage.sql.exec(
      `INSERT INTO removed (thread, version, removed) VALUES (?1, ?2, ?3)
       ON CONFLICT (thread) DO UPDATE SET version = excluded.version, removed = excluded.removed
       WHERE excluded.version > removed.version`,
      thread,
      version,
      removed ? 1 : 0,
    );
    cursor.toArray();
    return cursor.rowsWritten > 0;
  }

  private setBlocked(version: number, blocked: boolean): boolean {
    const cursor = this.ctx.storage.sql.exec(
      `INSERT INTO block (id, version, blocked) VALUES (1, ?1, ?2)
       ON CONFLICT (id) DO UPDATE SET version = excluded.version, blocked = excluded.blocked
       WHERE excluded.version > block.version`,
      version,
      blocked ? 1 : 0,
    );
    cursor.toArray();
    return cursor.rowsWritten > 0;
  }
}

/** The room's storage schema. Bump ROOM_SCHEMA and add a step to change it later. */
export const ROOM_SCHEMA = 1;

function migrate(storage: DurableObjectStorage): void {
  const sql = storage.sql;
  storage.transactionSync(() => {
    sql.exec(`CREATE TABLE IF NOT EXISTS room_schema (version INTEGER NOT NULL)`);
    const row = sql.exec<{ version: number }>(`SELECT version FROM room_schema`).toArray()[0];
    const version = row?.version ?? 0;
    if (version < 1) {
      sql.exec(`CREATE TABLE removed (thread TEXT PRIMARY KEY, version INTEGER NOT NULL, removed INTEGER NOT NULL)`);
      sql.exec(`CREATE TABLE block (id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL, blocked INTEGER NOT NULL)`);
    }
    // Later: if (version < 2) { ... }
    if (version < ROOM_SCHEMA) {
      sql.exec(`DELETE FROM room_schema`);
      sql.exec(`INSERT INTO room_schema (version) VALUES (?)`, ROOM_SCHEMA);
    }
  });
}

function full(): Response {
  return errorResponse("rate_limited", { "Retry-After": String(FULL_RETRY_AFTER_S) });
}

function isOpen(ws: WebSocket): boolean {
  return ws.readyState === WebSocket.OPEN;
}

/** `work`, or a rejection once `ms` have passed. */
function deadline<T>(work: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | null = null;
  const late = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error("admission deadline")), ms);
  });
  return Promise.race([work, late]).finally(() => clearTimeout(timer));
}

/** A socket that closed meanwhile throws on send; it has nothing left to receive. */
function send(ws: WebSocket, frame: LiveFrame): void {
  try {
    ws.send(JSON.stringify(frame));
  } catch {
    // closed
  }
}

function close(ws: WebSocket, code?: number, reason?: string): void {
  try {
    if (code === undefined) ws.close();
    else ws.close(code, reason);
  } catch {
    // already closed
  }
}
