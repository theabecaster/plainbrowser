// One Durable Object per site: the live sockets of that site's threads (site-chat.md, section 7).
//
// Admission. A socket joins in one ordered handoff: the room notes the connection as pending,
// reads the thread's access and its replay from D1 in one round trip, then, with no await
// between, checks that nothing revoked it meanwhile, accepts the socket, sends the replay and the
// live frames that arrived during the read (minus duplicates), and only then lets broadcasts
// reach it. A pending connection is never in the runtime's socket list, so `publish` cannot send
// to it early; it queues frames for it instead. Pending connections live only while their
// request is in flight, when the room cannot hibernate, so they need no attachment; every
// accepted socket is ready, and its attachment carries what must survive hibernation.
//
// Moderation is ordered with admission the same way: `closeThread` and `closeSite` revoke
// pending connections and close accepted ones synchronously, and anything admitted after them
// reads the new state from D1 (the moderation path commits before it calls the room).
//
// Presence. A new socket hears its own count at once. Everyone else hears changes from one
// coalesced pass (an alarm at most every PRESENCE_DELAY_MS), and only when their count changed,
// so a burst of N connections costs O(N) frames, not O(N^2). An alarm does not keep the room
// awake; each pass is billed as one request plus its few milliseconds, and one setAlarm is one
// row written. An idle room schedules nothing.
import { DurableObject } from "cloudflare:workers";
import { errorResponse } from "./http";
import { FULL_RETRY_AFTER_S, PRESENCE_DELAY_MS, SITE_SOCKET_LIMIT, THREAD_SOCKET_LIMIT } from "./limits";
import { readAdmission, type Admission } from "./store";
import type { LiveFrame } from "./types";

/** What each accepted socket carries across hibernation. Its tag is the thread id. */
interface Attachment {
  thread: string;
  /** The highest seq the replay sent: live message frames at or under it are not sent again. */
  through: number;
  /** The last `here` count the socket was sent. */
  here: number;
}

interface Pending {
  thread: string;
  /** Frames published while the admission read was in flight, in order. */
  frames: LiveFrame[];
  /** Set by moderation while pending: the connection is refused with this code. */
  revoked: "removed" | "blocked_site" | null;
}

/** The Worker's request to the room. Not reachable from outside: only the Worker holds the stub. */
export function connectRequest(thread: string, after: number): Request {
  const url = new URL("https://room.internal/connect");
  url.searchParams.set("thread", thread);
  url.searchParams.set("after", String(after));
  return new Request(url, { headers: { Upgrade: "websocket" } });
}

export class SiteRoom extends DurableObject<Env> {
  /** The contract's limits. A field so tests can lower them. */
  limits = { thread: THREAD_SOCKET_LIMIT, site: SITE_SOCKET_LIMIT };
  /** The admission read. A field so tests can delay or fail it. */
  load: (thread: string, after: number) => Promise<Admission> = (thread, after) => readAdmission(this.env.DB, thread, after);

  private readonly pending = new Set<Pending>();
  private presenceScheduled = false;

  /** Opens a socket on one thread. */
  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const thread = url.searchParams.get("thread");
    const after = Number(url.searchParams.get("after"));
    if (request.headers.get("Upgrade") !== "websocket" || !thread || !Number.isSafeInteger(after) || after < 0) {
      return errorResponse("bad_request");
    }
    if (this.isFull(thread)) return errorResponse("rate_limited", { "Retry-After": String(FULL_RETRY_AFTER_S) });

    const entry: Pending = { thread, frames: [], revoked: null };
    this.pending.add(entry);
    let admission: Admission;
    try {
      admission = await this.load(thread, after);
    } catch {
      return errorResponse("internal");
    } finally {
      this.pending.delete(entry);
    }

    // The handoff: no await from here to the end, so no publish or close can interleave.
    if (entry.revoked) return errorResponse(entry.revoked);
    if (!admission.access.ok) return errorResponse(admission.access.code);
    const [client, server] = Object.values(new WebSocketPair()) as [WebSocket, WebSocket];
    this.ctx.acceptWebSocket(server, [thread]);
    let through = after;
    if (admission.replay === null) {
      send(server, { type: "resync" });
    } else {
      for (const message of admission.replay) {
        send(server, { type: "message", message });
        through = message.seq;
      }
    }
    for (const frame of entry.frames) {
      if (frame.type === "message") {
        if (frame.message.seq <= through) continue;
        through = frame.message.seq;
      }
      send(server, frame);
    }
    const here = this.count(thread);
    server.serializeAttachment({ thread, through, here } satisfies Attachment);
    send(server, { type: "here", count: here });
    this.schedulePresence();
    return new Response(null, { status: 101, webSocket: client });
  }

  /**
   * The write path's entry point (phase 2): a frame for every socket on the thread, now or, for
   * a connection being admitted, at its handoff. A `removed` state closes the thread's sockets.
   */
  async publish(thread: string, frame: LiveFrame): Promise<void> {
    if (frame.type === "state" && frame.state === "removed") return this.closeThread(thread);
    for (const ws of this.ctx.getWebSockets(thread)) {
      if (frame.type === "message" && frame.message.seq <= attachment(ws).through) continue;
      send(ws, frame);
    }
    for (const entry of this.pending) if (entry.thread === thread) entry.frames.push(frame);
  }

  /** Moderation removed a thread: its sockets get the `removed` state and close. */
  async closeThread(thread: string): Promise<void> {
    for (const entry of this.pending) if (entry.thread === thread) entry.revoked = "removed";
    for (const ws of this.ctx.getWebSockets(thread)) {
      send(ws, { type: "state", state: "removed" });
      close(ws, 1000, "removed");
    }
  }

  /** The site was blocked: every socket in the room closes. */
  async closeSite(): Promise<void> {
    for (const entry of this.pending) entry.revoked = "blocked_site";
    for (const ws of this.ctx.getWebSockets()) close(ws, 1000, "blocked");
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

  override async webSocketClose(_ws: WebSocket, _code: number, _reason: string, _wasClean: boolean): Promise<void> {
    this.schedulePresence();
  }

  override async webSocketError(_ws: WebSocket, _error: unknown): Promise<void> {
    this.schedulePresence();
  }

  /** The presence pass: each open socket hears its thread's count if it changed. */
  override async alarm(): Promise<void> {
    this.presenceScheduled = false;
    const counts = new Map<string, number>();
    for (const ws of this.ctx.getWebSockets()) {
      if (ws.readyState !== WebSocket.OPEN) continue;
      const a = attachment(ws);
      let count = counts.get(a.thread);
      if (count === undefined) {
        count = this.count(a.thread);
        counts.set(a.thread, count);
      }
      if (count === a.here) continue;
      send(ws, { type: "here", count });
      ws.serializeAttachment({ ...a, here: count } satisfies Attachment);
    }
  }

  private schedulePresence(): void {
    if (this.presenceScheduled) return;
    this.presenceScheduled = true;
    void (async () => {
      // After an eviction the flag is gone, but the alarm is not: never push it later.
      if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + PRESENCE_DELAY_MS);
    })().catch(() => {
      this.presenceScheduled = false;
    });
  }

  /** Over a limit, counting connections being admitted. */
  private isFull(thread: string): boolean {
    let pendingHere = 0;
    for (const entry of this.pending) if (entry.thread === thread) pendingHere += 1;
    return (
      this.ctx.getWebSockets(thread).length + pendingHere >= this.limits.thread ||
      this.ctx.getWebSockets().length + this.pending.size >= this.limits.site
    );
  }

  private count(thread: string): number {
    return this.ctx.getWebSockets(thread).filter((ws) => ws.readyState === WebSocket.OPEN).length;
  }
}

function attachment(ws: WebSocket): Attachment {
  return ws.deserializeAttachment() as Attachment;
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
