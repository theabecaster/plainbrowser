import { evictDurableObject } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import type { LiveFrame, Message } from "../src/types";
import { addDirectThread, addMessages, addThread, blockSite, get, threadId, uniqueSite } from "./fixtures";

interface Socket {
  ws: WebSocket;
  frames: LiveFrame[];
  /** Resolves once `count` frames in all have arrived. */
  until(count: number): Promise<LiveFrame[]>;
  closed: Promise<CloseEvent>;
}

async function open(thread: string, after = 0): Promise<Socket> {
  const response = await get(`/v1/t/${thread}/live?after=${after}`, { headers: { Upgrade: "websocket" } });
  expect(response.status).toBe(101);
  const ws = response.webSocket;
  if (!ws) throw new Error("no socket");
  const frames: LiveFrame[] = [];
  const waiters: { count: number; resolve: (f: LiveFrame[]) => void }[] = [];
  ws.addEventListener("message", (event) => {
    frames.push(JSON.parse(event.data as string) as LiveFrame);
    for (const w of [...waiters]) {
      if (frames.length >= w.count) {
        waiters.splice(waiters.indexOf(w), 1);
        w.resolve(frames.slice());
      }
    }
  });
  const closed = new Promise<CloseEvent>((resolve) => ws.addEventListener("close", resolve));
  ws.accept();
  const until = (count: number) =>
    new Promise<LiveFrame[]>((resolve, reject) => {
      if (frames.length >= count) return resolve(frames.slice());
      const timer = setTimeout(() => reject(new Error(`timed out at ${frames.length} of ${count} frames: ${JSON.stringify(frames)}`)), 5000);
      waiters.push({ count, resolve: (f) => (clearTimeout(timer), resolve(f)) });
    });
  return { ws, frames, until, closed };
}

function room(site: string) {
  return env.ROOMS.get(env.ROOMS.idFromName(site));
}

function message(seq: number, body = `live ${seq}`): Message {
  return { seq, author: null, body, createdAt: 9000 + seq, replyTo: null, deleted: false, hidden: false };
}

const seqsOf = (frames: LiveFrame[]) => frames.flatMap((f) => (f.type === "message" ? [f.message.seq] : []));

/** Lets queued frames arrive, to check that nothing more does. */
const settle = () => new Promise((resolve) => setTimeout(resolve, 100));

describe("GET /v1/t/{id}/live", () => {
  it("sends the messages after `after`, then here", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{ body: "one" }, { body: "two", replyTo: 1 }, { body: "three", deleted: true }]);
    const s = await open(id, 1);
    const frames = await s.until(3);
    expect(frames[0]).toEqual({
      type: "message",
      message: { seq: 2, author: null, body: "two", createdAt: 1002, replyTo: 1, deleted: false, hidden: false },
    });
    expect(frames[1]).toMatchObject({ type: "message", message: { seq: 3, deleted: true, body: null } });
    expect(frames[2]).toEqual({ type: "here", count: 1 });
    s.ws.close(1000);
  });

  it("with nothing new, only here", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{}, {}]);
    const s = await open(id, 2);
    expect(await s.until(1)).toEqual([{ type: "here", count: 1 }]);
    await settle();
    expect(s.frames).toHaveLength(1);
    s.ws.close(1000);
  });

  it("catches up a long thread in order, across several reads", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, Array.from({ length: 230 }, () => ({})));
    const s = await open(id, 0);
    const frames = await s.until(231);
    expect(seqsOf(frames)).toEqual(Array.from({ length: 230 }, (_, i) => i + 1));
    expect(frames[230]).toEqual({ type: "here", count: 1 });
    s.ws.close(1000);
  });

  it("sends here to everyone on connect and disconnect, per thread", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    const a = await open(id);
    await a.until(1);
    const b = await open(id);
    expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
    expect((await a.until(2))[1]).toEqual({ type: "here", count: 2 });

    // A socket on another thread of the same site counts there, not here.
    const c = await open(other);
    expect(await c.until(1)).toEqual([{ type: "here", count: 1 }]);
    expect(await room(site).here(id)).toBe(2);
    expect(await room(site).here(other)).toBe(1);

    b.ws.close(1000);
    expect((await a.until(3))[2]).toEqual({ type: "here", count: 1 });
    await settle();
    expect(a.frames).toHaveLength(3);
    expect(c.frames).toHaveLength(1);
    a.ws.close(1000);
    c.ws.close(1000);
  });

  it("is held by the room named by the thread's site", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const s = await open(id);
    await s.until(1);
    expect(await room(site).here(id)).toBe(1);
    expect(await room(uniqueSite()).here(id)).toBe(0);
    s.ws.close(1000);
  });

  it("publish sends the write path's frames to that thread's sockets only", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    await addMessages(id, [{}]);
    const s = await open(id, 0);
    const o = await open(other, 0);
    await s.until(2);
    await o.until(1);

    await room(site).publish(id, { type: "message", message: message(2) });
    await room(site).publish(id, { type: "deleted", seq: 1 });
    await room(site).publish(id, { type: "hidden", seq: 2, hidden: true });
    await room(site).publish(id, { type: "state", state: "locked" });
    const frames = await s.until(6);
    expect(frames.slice(2)).toEqual([
      { type: "message", message: message(2) },
      { type: "deleted", seq: 1 },
      { type: "hidden", seq: 2, hidden: true },
      { type: "state", state: "locked" },
    ]);
    await settle();
    expect(o.frames).toHaveLength(1);
    s.ws.close(1000);
    o.ws.close(1000);
  });

  it("does not resend a message the catch-up already sent", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    await addMessages(id, [{}, {}]);
    const s = await open(id, 0);
    await s.until(3);
    // The write path broadcasts seq 2 late (it raced the catch-up): not sent twice.
    await room(site).publish(id, { type: "message", message: message(2) });
    await room(site).publish(id, { type: "message", message: message(3) });
    const frames = await s.until(4);
    expect(seqsOf(frames)).toEqual([1, 2, 3]);
    await settle();
    expect(s.frames).toHaveLength(4);
    s.ws.close(1000);
  });

  it("a removed state is sent, then the sockets close", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const s = await open(id);
    await s.until(1);
    await room(site).publish(id, { type: "state", state: "removed" });
    expect((await s.until(2))[1]).toEqual({ type: "state", state: "removed" });
    const event = await s.closed;
    expect(event.code).toBe(1000);
  });

  it("ignores frames the app sends", async () => {
    const id = await addThread({ site: uniqueSite() });
    const s = await open(id);
    await s.until(1);
    s.ws.send(JSON.stringify({ type: "message", body: "hi" }));
    s.ws.send("garbage");
    await settle();
    expect(s.frames).toHaveLength(1);
    expect(s.ws.readyState).toBe(WebSocket.OPEN);
    s.ws.close(1000);
  });

  describe("after hibernation", () => {
    it("counts, catches up and publishes from the runtime's sockets, not memory", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await addMessages(id, [{}]);
      const a = await open(id, 0);
      await a.until(2);

      await evictDurableObject(room(site));

      // A new socket after the eviction sees the old one in the count...
      const b = await open(id, 1);
      expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
      expect((await a.until(3))[2]).toEqual({ type: "here", count: 2 });
      expect(await room(site).here(id)).toBe(2);

      await evictDurableObject(room(site));

      // ...the catch-up mark survives in the attachment (seq 1 is not resent to `a`)...
      await room(site).publish(id, { type: "message", message: message(1) });
      await room(site).publish(id, { type: "message", message: message(2) });
      expect(seqsOf(await a.until(4))).toEqual([1, 2]);
      expect(seqsOf(await b.until(2))).toEqual([2]);

      await evictDurableObject(room(site));

      // ...and a close after eviction still tells the rest.
      b.ws.close(1000);
      expect((await a.until(5))[4]).toEqual({ type: "here", count: 1 });
      a.ws.close(1000);
    });
  });

  describe("refusals", () => {
    it("without an Upgrade header: 426", async () => {
      const id = await addThread({ site: uniqueSite() });
      const response = await get(`/v1/t/${id}/live?after=0`);
      expect(response.status).toBe(426);
      expect(response.headers.get("Upgrade")).toBe("websocket");
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    });

    it.each(["", "?after=", "?after=-1", "?after=x", "?after=1.5"])("a bad after (%s): 400", async (query) => {
      const id = await addThread({ site: uniqueSite() });
      const response = await get(`/v1/t/${id}/live${query}`, { headers: { Upgrade: "websocket" } });
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    });

    it.each([
      ["unknown", async (): Promise<string> => threadId(), 404, "not_found"],
      ["malformed", async (): Promise<string> => "bad-id", 404, "not_found"],
      ["direct message", addDirectThread, 404, "not_found"],
      ["removed", async (): Promise<string> => addThread({ site: uniqueSite(), state: "removed" }), 410, "removed"],
      [
        "blocked site",
        async () => {
          const site = uniqueSite();
          const id = await addThread({ site });
          await blockSite(site);
          return id;
        },
        403,
        "blocked_site",
      ],
    ] as const)("a %s thread: %i", async (_, make, status, code) => {
      const id = await make();
      const response = await get(`/v1/t/${id}/live?after=0`, { headers: { Upgrade: "websocket" } });
      expect(response.status).toBe(status);
      expect(await response.json()).toEqual({ error: { code } });
    });
  });
});
