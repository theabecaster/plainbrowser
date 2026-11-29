// One Durable Object per site: the live sockets of that site's threads (site-chat.md, section 7).
//
// Hibernation-safe: the only state that matters lives in the runtime (the accepted sockets, their
// tags and attachments), so an evicted and woken room behaves the same. Counts come from
// getWebSockets, never from a field. The one in-memory map below only orders work that is in
// flight, and an idle room (the only kind that is evicted) has none.
import { DurableObject } from "cloudflare:workers";
import { readAfter, CATCH_UP_CHUNK } from "./store";
import type { LiveFrame } from "./types";

/** What each socket carries across hibernation. Its tag is the thread id as well. */
interface Attachment {
  thread: string;
  /** The highest seq the catch-up sent: live message frames at or under it are not sent again. */
  through: number;
}

/** The Worker's request to the room. Not reachable from outside: only the Worker holds the stub. */
export function connectRequest(thread: string, after: number): Request {
  const url = new URL("https://room.internal/connect");
  url.searchParams.set("thread", thread);
  url.searchParams.set("after", String(after));
  return new Request(url, { headers: { Upgrade: "websocket" } });
}

export class SiteRoom extends DurableObject<Env> {
  /** Per thread, the tail of the work queued for its sockets: catch-ups and broadcasts in order. */
  private readonly queues = new Map<string, Promise<void>>();

  /** Opens a socket on one thread: catch-up first, then a `here` frame. */
  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const thread = url.searchParams.get("thread");
    const after = Number(url.searchParams.get("after"));
    if (request.headers.get("Upgrade") !== "websocket" || !thread || !Number.isSafeInteger(after) || after < 0) {
      return new Response(null, { status: 400 });
    }
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.ctx.acceptWebSocket(server, [thread]);
    server.serializeAttachment({ thread, through: after } satisfies Attachment);
    try {
      await this.inOrder(thread, () => this.catchUp(server, thread, after));
    } catch {
      // D1 failed: the app's reconnect schedule tries again.
      close(server, 1011, "unavailable");
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  /**
   * The write path's entry point (phase 2): sends a frame to every socket on the thread. A
   * `removed` state also closes them.
   */
  async publish(thread: string, frame: LiveFrame): Promise<void> {
    await this.inOrder(thread, () => {
      const text = JSON.stringify(frame);
      for (const ws of this.ctx.getWebSockets(thread)) {
        if (frame.type === "message" && frame.message.seq <= attachment(ws).through) continue;
        send(ws, text);
        if (frame.type === "state" && frame.state === "removed") close(ws, 1000, "removed");
      }
    });
  }

  /** The count of open sockets on a thread ("3 here"). */
  async here(thread: string): Promise<number> {
    return this.openSockets(thread).length;
  }

  // The app sends only protocol pings, which the runtime answers without waking the room.
  override async webSocketMessage(): Promise<void> {}

  override async webSocketClose(ws: WebSocket): Promise<void> {
    this.left(ws);
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
    this.left(ws);
  }

  private async catchUp(ws: WebSocket, thread: string, after: number): Promise<void> {
    let through = after;
    for (;;) {
      const messages = await readAfter(this.env.DB, thread, through);
      for (const message of messages) send(ws, JSON.stringify({ type: "message", message } satisfies LiveFrame));
      through = messages.at(-1)?.seq ?? through;
      if (messages.length < CATCH_UP_CHUNK) break;
    }
    if (ws.readyState !== WebSocket.OPEN) return;
    ws.serializeAttachment({ thread, through } satisfies Attachment);
    this.sendHere(thread);
  }

  /** A socket went away: the others on its thread hear the new count. */
  private left(ws: WebSocket): void {
    const thread = attachment(ws).thread;
    this.sendHere(thread, ws);
  }

  private sendHere(thread: string, leaving?: WebSocket): void {
    const sockets = this.openSockets(thread, leaving);
    const text = JSON.stringify({ type: "here", count: sockets.length } satisfies LiveFrame);
    for (const ws of sockets) send(ws, text);
  }

  private openSockets(thread: string, leaving?: WebSocket): WebSocket[] {
    return this.ctx.getWebSockets(thread).filter((ws) => ws !== leaving && ws.readyState === WebSocket.OPEN);
  }

  /** Runs `work` after everything already queued for the thread, so frames keep their order. */
  private inOrder(thread: string, work: () => Promise<void> | void): Promise<void> {
    const previous = this.queues.get(thread) ?? Promise.resolve();
    const next = previous.then(work, work);
    const tail = next.catch(() => {});
    this.queues.set(thread, tail);
    void tail.then(() => {
      if (this.queues.get(thread) === tail) this.queues.delete(thread);
    });
    return next;
  }
}

function attachment(ws: WebSocket): Attachment {
  return ws.deserializeAttachment() as Attachment;
}

/** A socket that closed meanwhile throws on send; it has nothing left to receive. */
function send(ws: WebSocket, text: string): void {
  try {
    ws.send(text);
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
