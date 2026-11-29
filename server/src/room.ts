// One Durable Object per site: the live sockets of that site's threads (site-chat.md, section 7).
//
// The server replays nothing on a socket (the app subscribes, then fetches the newest page), so
// admission is: refuse if closed or full, check the thread in D1, check again, accept, send here.
//
// The room is the authority for "closed". It keeps removed threads and site blocks in its own
// SQLite storage, read synchronously. Moderation calls closeThread/closeSite BEFORE its D1 write;
// they record the flag and close the sockets at once. Admission checks the flags before its D1
// read and again after it, with no await between that check and the accept, so no socket is
// admitted once a close has entered the room. Every operation is idempotent: an interrupted
// moderation is simply repeated. reopenThread/unblockSite undo them (after the D1 write).
//
// Presence: a new socket hears its own count at once; the others hear changes from one pass
// per room, run by an alarm at most every PRESENCE_DELAY_MS, and only when their count changed.
// So a burst of N connections costs O(N) frames. An alarm does not keep the room awake.
import { DurableObject } from "cloudflare:workers";
import { errorResponse } from "./http";
import { FULL_RETRY_AFTER_S, PRESENCE_DELAY_MS, SITE_SOCKET_LIMIT, THREAD_SOCKET_LIMIT } from "./limits";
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
  /** The contract's limits. Fields so tests can lower or break them. */
  limits = { thread: THREAD_SOCKET_LIMIT, site: SITE_SOCKET_LIMIT };
  load: (thread: string) => Promise<ThreadAccess> = (thread) => readThread(this.env.DB, thread);
  armAlarm: () => Promise<void> = async () => {
    // After an eviction the in-memory flag is gone, but the alarm is not: never push it later.
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + PRESENCE_DELAY_MS);
  };

  private presenceScheduled = false;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS removed (thread TEXT PRIMARY KEY);
      CREATE TABLE IF NOT EXISTS blocked (site TEXT PRIMARY KEY);`);
  }

  /** Opens a socket on one thread. */
  override async fetch(request: Request): Promise<Response> {
    const thread = new URL(request.url).searchParams.get("thread");
    if (request.headers.get("Upgrade") !== "websocket" || !thread) return errorResponse("bad_request");
    const early = this.refusal(thread);
    if (early) return early;
    let access: ThreadAccess;
    try {
      access = await this.load(thread);
    } catch {
      return errorResponse("internal");
    }
    if (!access.ok) return errorResponse(access.code);
    // No await from here on: a close or a connection that entered during the read counts now.
    const late = this.refusal(thread);
    if (late) return late;
    const [client, server] = Object.values(new WebSocketPair()) as [WebSocket, WebSocket];
    this.ctx.acceptWebSocket(server, [thread]);
    const here = this.count(thread);
    server.serializeAttachment({ thread, here } satisfies Attachment);
    send(server, { type: "here", count: here });
    this.schedulePresence();
    return new Response(null, { status: 101, webSocket: client });
  }

  /** The write path's broadcast (phase 2). A `removed` state closes the thread instead. */
  async publish(thread: string, frame: LiveFrame): Promise<void> {
    if (frame.type === "state" && frame.state === "removed") return this.closeThread(thread);
    for (const ws of this.ctx.getWebSockets(thread)) send(ws, frame);
  }

  /** Moderation, before its D1 write: the thread is removed here from now on. */
  async closeThread(thread: string): Promise<void> {
    this.ctx.storage.sql.exec(`INSERT OR IGNORE INTO removed (thread) VALUES (?)`, thread);
    for (const ws of this.ctx.getWebSockets(thread)) {
      send(ws, { type: "state", state: "removed" });
      close(ws, 1000, "removed");
    }
  }

  async reopenThread(thread: string): Promise<void> {
    this.ctx.storage.sql.exec(`DELETE FROM removed WHERE thread = ?`, thread);
  }

  /** Moderation, before its D1 write: `site` (this room's site or its host) is blocked. */
  async closeSite(site: string): Promise<void> {
    this.ctx.storage.sql.exec(`INSERT OR IGNORE INTO blocked (site) VALUES (?)`, site);
    for (const ws of this.ctx.getWebSockets()) close(ws, 1000, "blocked");
  }

  async unblockSite(site: string): Promise<void> {
    this.ctx.storage.sql.exec(`DELETE FROM blocked WHERE site = ?`, site);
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
    else close(ws, 1011, "");
    this.schedulePresence();
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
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

  /** Closed, blocked or full, as an error response; null when the thread may take a socket. */
  private refusal(thread: string): Response | null {
    const sql = this.ctx.storage.sql;
    if (sql.exec(`SELECT 1 FROM blocked LIMIT 1`).toArray().length > 0) return errorResponse("blocked_site");
    if (sql.exec(`SELECT 1 FROM removed WHERE thread = ?`, thread).toArray().length > 0) return errorResponse("removed");
    const all = this.ctx.getWebSockets().filter(isOpen).length;
    if (this.count(thread) >= this.limits.thread || all >= this.limits.site) {
      return errorResponse("rate_limited", { "Retry-After": String(FULL_RETRY_AFTER_S) });
    }
    return null;
  }

  /** Open sockets only: a closing one no longer holds a place. */
  private count(thread: string): number {
    return this.ctx.getWebSockets(thread).filter(isOpen).length;
  }
}

function isOpen(ws: WebSocket): boolean {
  return ws.readyState === WebSocket.OPEN;
}

/** A socket that closed meanwhile throws on send; it has nothing left to receive. */
function send(ws: WebSocket, frame: LiveFrame): void {
  try {
    ws.send(JSON.stringify(frame));
  } catch {
    // closed
  }
}

function close(ws: WebSocket, code: number, reason: string): void {
  try {
    ws.close(code, reason);
  } catch {
    // already closed
  }
}
